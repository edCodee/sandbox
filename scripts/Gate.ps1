<#
.SYNOPSIS
    Gate de calidad del proyecto: lo que no pasa por aquí no llega a main.
.DESCRIPTION
    Primero los pasos de todo el repositorio: finales de línea, codificación, secretos,
    archivos .env y carpetas sin componente. Después, los pasos de cada componente
    seleccionado. La última línea es GATE OK o GATE FAILED: <componente>/<paso>,
    con exit code 0 o 1.
#>
[CmdletBinding()]
param(
    # Componentes a verificar: all, changed o una lista con sus nombres.
    [string[]] $Scope = @('all'),

    # Solo compila y hace la verificación estática: lo usa el hook pre-commit.
    [switch] $Quick,

    # No escribe evidencia en docs/: lo usan el pre-push y el CI.
    [switch] $NoEvidence,

    # Sprint de la evidencia, con dos dígitos: escribe docs/evidence/sprint-NN/gate.txt.
    [ValidatePattern('^\d{2}$')]
    [string] $Sprint,

    # Incluye los tests instrumentados de los componentes que los tienen.
    [switch] $Device
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# La salida va en UTF-8 para que las tildes lleguen intactas a la consola, al CI y a la evidencia.
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

# Sin -NoEvidence el gate debe dejar su evidencia, y sin sprint no sabe dónde: falla antes de
# ejecutar nada, para que un cierre de sprint nunca termine sin gate.txt.
if (-not $NoEvidence -and -not $Sprint) {
    Write-Host 'Falta -Sprint NN (por ejemplo, -Sprint 02) o -NoEvidence.'
    'GATE FAILED: repo/evidence'
    exit 1
}

$root = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $root

$results = [System.Collections.Generic.List[pscustomobject]]::new()

# Conteos por suite, leídos de los reportes de cada componente; el resumen los imprime al final.
$testCounts = [System.Collections.Generic.List[string]]::new()

# -Quick omite los tests, sus reportes y lo que levanta contenedores; la compilación y la
# verificación estática corren siempre.
$quickSkippedSteps = @('clean', 'tests', 'counts')

# Un paso fallido no corta el gate: se registra y se sigue, para que el resumen muestre todos
# los problemas de una vez. El exit code final sí refleja el fallo.
function Invoke-GateStep([string] $Component, [string] $Step, [scriptblock] $Action) {
    if ($Quick -and $quickSkippedSteps -contains $Step) { return }
    Write-Host "--- $Component/$Step"
    # LASTEXITCODE conserva el valor del último comando nativo: sin reiniciarlo, un paso de
    # PowerShell puro heredaría el fallo de un paso anterior.
    $global:LASTEXITCODE = 0
    try {
        & $Action
        if ($LASTEXITCODE -ne 0) { throw "exit code $LASTEXITCODE" }
        $results.Add([pscustomobject]@{ Component = $Component; Step = $Step; Ok = $true; Detail = '' })
    }
    catch {
        $results.Add([pscustomobject]@{ Component = $Component; Step = $Step; Ok = $false; Detail = $_.Exception.Message })
    }
}

# Lista de Git separada por NUL (-z): las rutas llegan sin comillas ni escapes, con cualquier carácter, sin
# depender de core.quotePath. Se leen todos los bytes desde el proceso y después se decodifican en UTF-8 estricto:
# PowerShell parte en líneas la salida de un comando nativo, y una decodificación permisiva convertiría dos
# nombres distintos en el mismo. Un nombre que no es UTF-8 válido hace fallar el paso; no se confunde con otro.
function Get-GitNulList([string[]] $GitArgs) {
    $start = [System.Diagnostics.ProcessStartInfo]::new('git')
    foreach ($argument in $GitArgs) { $start.ArgumentList.Add($argument) }
    $start.WorkingDirectory = $root
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        # stderr se lee en paralelo: si su búfer se llenara, git se bloquearía y stdout no terminaría.
        $errors = $process.StandardError.ReadToEndAsync()
        $buffer = [System.IO.MemoryStream]::new()
        $process.StandardOutput.BaseStream.CopyTo($buffer)
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "git $($GitArgs -join ' ') terminó con código $($process.ExitCode): $($errors.Result.Trim())" }
        # Se decodifica después de leer todo: un error de decodificación no deja a git esperando con la salida a medias.
        try { $decoded = [System.Text.UTF8Encoding]::new($false, $true).GetString($buffer.ToArray()) }
        catch { throw "git $($GitArgs -join ' ') devolvió una ruta que no es UTF-8 válido: no se revisa para no confundirla con otra." }
        @($decoded.Split([char]0) | Where-Object { $_ -ne '' })
    }
    finally {
        $process.Dispose()
    }
}

# Bytes exactos de un objeto de Git. PowerShell decodifica como texto la salida de un comando
# nativo, y esa conversión perdería el BOM y los finales de línea que el gate revisa.
function Get-GitBlobBytes([string] $Spec) {
    $start = [System.Diagnostics.ProcessStartInfo]::new('git')
    foreach ($argument in 'cat-file', 'blob', $Spec) { $start.ArgumentList.Add($argument) }
    $start.WorkingDirectory = $root
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        # stderr se lee en paralelo: si su búfer se llenara, git se bloquearía y stdout no terminaría.
        $errors = $process.StandardError.ReadToEndAsync()
        $buffer = [System.IO.MemoryStream]::new()
        $process.StandardOutput.BaseStream.CopyTo($buffer)
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "git cat-file blob $Spec terminó con código $($process.ExitCode): $($errors.Result.Trim())" }
        , $buffer.ToArray()
    }
    finally {
        $process.Dispose()
    }
}

# Entradas del índice con su información de finales de línea (i/) y su ruta.
function Get-GitEolEntries {
    @(Get-GitNulList @('ls-files', '--eol', '-z') | ForEach-Object {
        $info, $path = $_ -split "`t", 2
        [pscustomobject]@{ Info = $info; Path = $path }
    })
}

# Clase de cada ruta según los atributos del índice: 'text' si declara text o eol, 'binary' si declara
# -text, y 'auto' si deja decidir a Git (text=auto o sin atributo). Los atributos se leen del .gitattributes
# preparado (--cached): uno modificado sin git add no cambia lo que se revisa. El attr/ de git ls-files --eol
# sale de la copia de trabajo y la clasificación i/ es una heurística de Git: ninguno sirve para decidir.
function Get-GitIndexTextClass([string[]] $Paths) {
    $class = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    if ($Paths.Count -eq 0) { return , $class }
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $start = [System.Diagnostics.ProcessStartInfo]::new('git')
    # core.attributesFile a /dev/null: los atributos globales del usuario no cuentan. GIT_ATTR_NOSYSTEM:
    # tampoco los de la instalación de Git. Los de .git/info/attributes los rechaza repo/attributes.
    foreach ($argument in '-c', 'core.attributesFile=/dev/null', 'check-attr', '--cached', '--stdin', '-z', 'text', 'eol') { $start.ArgumentList.Add($argument) }
    $start.Environment['GIT_ATTR_NOSYSTEM'] = '1'
    $start.WorkingDirectory = $root
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardInputEncoding = $utf8
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        # stdout y stderr se leen en paralelo mientras se escriben las rutas: git responde a medida que lee.
        $buffer = [System.IO.MemoryStream]::new()
        $copy = $process.StandardOutput.BaseStream.CopyToAsync($buffer)
        $errors = $process.StandardError.ReadToEndAsync()
        $process.StandardInput.Write(($Paths -join "`0") + "`0")
        $process.StandardInput.Close()
        $process.WaitForExit()
        $copy.Wait()
        if ($process.ExitCode -ne 0) { throw "git check-attr --cached terminó con código $($process.ExitCode): $($errors.Result.Trim())" }
        # Con -z, la salida son ternas separadas por NUL: ruta, atributo y valor.
        $textValue = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        $eolValue = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        # Mismo UTF-8 estricto que las listas de rutas: una ruta que no se puede leer sin cambiarla hace fallar el paso.
        try { $decoded = [System.Text.UTF8Encoding]::new($false, $true).GetString($buffer.ToArray()) }
        catch { throw 'git check-attr devolvió una ruta que no es UTF-8 válido: no se revisa para no confundirla con otra.' }
        $fields = $decoded.Split([char]0)
        for ($i = 0; $i + 2 -lt $fields.Count; $i += 3) {
            if ($fields[$i + 1] -ceq 'text') { $textValue[$fields[$i]] = $fields[$i + 2] }
            elseif ($fields[$i + 1] -ceq 'eol') { $eolValue[$fields[$i]] = $fields[$i + 2] }
        }
        foreach ($path in $Paths) {
            $text = $null
            if (-not $textValue.TryGetValue($path, [ref]$text)) { $text = 'unspecified' }
            $eol = $null
            if (-not $eolValue.TryGetValue($path, [ref]$eol)) { $eol = 'unspecified' }
            $class[$path] = if ($text -ceq 'unset') { 'binary' }
                elseif ($text -ceq 'set' -or ($text -ceq 'unspecified' -and $eol -cin @('lf', 'crlf'))) { 'text' }
                else { 'auto' }
        }
        return , $class
    }
    finally {
        $process.Dispose()
    }
}

# --- Pasos de todo el repositorio: corren siempre, con cualquier scope

Invoke-GateStep 'repo' 'attributes' {
    # Lo que es texto lo deciden los .gitattributes versionados. Un .git/info/attributes no viaja
    # con el repositorio y Git lo aplica incluso con --cached, por encima de las reglas
    # versionadas: el mismo commit daría otro resultado en otra máquina. Se rechaza, no se ignora.
    $local = "$(git rev-parse --git-path info/attributes)".Trim()
    if ($LASTEXITCODE -ne 0) { throw "git rev-parse terminó con código $LASTEXITCODE" }
    if (Test-Path -LiteralPath $local -PathType Leaf) {
        $rules = @(Get-Content -LiteralPath $local | Where-Object { $_ -notmatch '^\s*(#|$)' })
        if ($rules.Count -gt 0) { throw "Atributos locales no versionados en ${local}: muévelos a .gitattributes o bórralos" }
    }
}

Invoke-GateStep 'repo' 'line-endings' {
    # Ningún archivo de texto llega al repositorio con CRLF. Se mira el índice: su contenido y sus
    # atributos preparados. Un archivo declarado binario con -text conserva sus bytes.
    $entries = @(Get-GitEolEntries)
    $class = Get-GitIndexTextClass @($entries | ForEach-Object Path)
    $bad = @($entries | Where-Object { $_.Info -match '^i/(crlf|mixed)\s' -and $class[$_.Path] -cne 'binary' } |
        ForEach-Object Path)
    if ($bad.Count -gt 0) { throw "CRLF en el índice: $($bad -join '; ')" }
}
Invoke-GateStep 'repo' 'encoding' {
    # Todo archivo de texto es UTF-8 válido, sin BOM, y termina con un salto de línea. Se revisa
    # el índice, no la copia de trabajo: su contenido y sus atributos preparados son exactamente lo
    # que entra al commit, aunque el archivo o el .gitattributes cambien después del git add.
    # Texto es lo que .gitattributes declara texto (text o eol) y, sin declaración, lo que Git detecta
    # como texto (i/lf, o i/none si no tiene ningún salto). Lo declarado binario con -text nunca se revisa.
    $strict = [System.Text.UTF8Encoding]::new($false, $true)
    $entries = @(Get-GitEolEntries)
    $class = Get-GitIndexTextClass @($entries | ForEach-Object Path)
    $bad = @(foreach ($entry in $entries) {
        if ($class[$entry.Path] -ceq 'binary' -or ($class[$entry.Path] -ceq 'auto' -and $entry.Info -notmatch '^i/(lf|none)\s')) { continue }
        $bytes = Get-GitBlobBytes ":$($entry.Path)"
        if ($bytes.Length -eq 0) { continue }
        $problems = @()
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $problems += 'BOM' }
        if ($bytes[-1] -ne 10) { $problems += 'sin salto final' }
        try { [void]$strict.GetString($bytes) } catch { $problems += 'no es UTF-8 válido' }
        if ($problems.Count -gt 0) { '{0}: {1}' -f $entry.Path, ($problems -join ', ') }
    })
    if ($bad.Count -gt 0) { throw "Codificación inválida: $($bad -join '; ')" }
}
Invoke-GateStep 'repo' 'secrets' {
    # Gitleaks revisa lo preparado en el commit y, fuera del pre-commit, cada commit de la rama:
    # en el árbol final ya no se ve un secreto agregado y borrado después.
    if (-not (Get-Command gitleaks -ErrorAction SilentlyContinue)) {
        throw 'Gitleaks no está instalado: winget install --id Gitleaks.Gitleaks --exact --version 8.30.1'
    }
    $target = @()
    if ($Quick) {
        $target = @('--pre-commit', '--staged')
    }
    else {
        # --remerge-diff (Git 2.35 o superior): sin él, git log no muestra los merges y un secreto agregado al resolver
        # un conflicto pasaba sin verse (O-01 del PR #2 de sandbox). Compara con el merge automático, así que no atribuye
        # a la rama lo que ya estaba en main.
        $log = @('--full-history', '--all', '--remerge-diff')
        # Sin origin/main, o sin commits propios sobre él (un push a main), se revisa todo el
        # historial: un rango vacío no revisaría nada.
        git rev-parse --verify --quiet origin/main | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $ahead = @(git rev-list origin/main..HEAD)
            if ($LASTEXITCODE -ne 0) { throw "git rev-list terminó con código $LASTEXITCODE" }
            if ($ahead.Count -gt 0) { $log = @('--remerge-diff', 'origin/main..HEAD') }
        }
        # Gitleaks termina con código 0 aunque git log falle, así que aprobaría sin revisar nada: un Git sin --remerge-diff
        # o un objeto que falta. La misma lectura se hace antes con Git, y su fallo detiene el paso.
        # Con un merge de tres o más padres, Git avisa, omite su diff y termina con código 0: Gitleaks no vería lo que se
        # agregó en él (B-01 del PR #57). No se puede revisar, así que no se aprueba.
        $range = @($log | Where-Object { $_ -notin @('--remerge-diff', '--full-history') })
        $octopus = @(git rev-list --min-parents=3 @range)
        if ($LASTEXITCODE -ne 0) { throw "git rev-list terminó con código $LASTEXITCODE" }
        if ($octopus.Count -gt 0) {
            $names = @($octopus | ForEach-Object { $_.Substring(0, 12) }) -join ', '
            throw "Merges de más de dos padres, que Git no muestra completos y Gitleaks no puede revisar: $names. Une las ramas de una en una"
        }
        git log -p -U0 @log > $null
        if ($LASTEXITCODE -ne 0) { throw "git log terminó con código ${LASTEXITCODE}: Gitleaks no revisaría toda la historia (--remerge-diff necesita Git 2.35 o superior)" }
        $target = @('--log-opts', ($log -join ' '))
    }
    # Las reglas son las de lo que se revisa: el .gitleaks.toml del índice antes de un commit y el de
    # HEAD al revisar la historia; un cambio solo en la copia de trabajo no las altera. Si no se puede
    # leer, el paso falla. Se entregan en un archivo temporal que se borra siempre.
    $configSpec = if ($Quick) { ':.gitleaks.toml' } else { 'HEAD:.gitleaks.toml' }
    $config = Join-Path ([System.IO.Path]::GetTempPath()) "gitleaks-$([guid]::NewGuid().ToString('N')).toml"
    $cleanupError = ''
    try {
        [System.IO.File]::WriteAllBytes($config, (Get-GitBlobBytes $configSpec))
        # --config explícito: una variable de entorno no puede cambiar las reglas.
        # --redact: el log nunca muestra el valor encontrado.
        gitleaks git @target --config $config --redact --no-banner --exit-code 99
        $code = $LASTEXITCODE
    }
    finally {
        # File.Delete nunca pide confirmación: Remove-Item pregunta ante una carpeta con contenido y dejaría el gate
        # esperando. Si no se puede borrar, la comprobación de abajo lo informa.
        try { [System.IO.File]::Delete($config) } catch { $cleanupError = $_.Exception.Message }
    }
    # Un temporal que no se pudo borrar queda fuera del repositorio y nadie lo revisaría: el paso falla y lo nombra,
    # también junto a otro fallo (M-02 del PR #32).
    # Un error al borrar cuenta aunque el archivo ya no se vea: sin acceso a la carpeta, "no existe" no demuestra nada (O-02 del PR #42).
    $left = $cleanupError -or (Test-Path -LiteralPath $config)
    $leftNote = if ($left) { "; además, no se pudo confirmar el borrado de la configuración temporal $config" } else { '' }
    # 99 = posibles secretos; cualquier otro código distinto de 0 = Gitleaks falló.
    if ($code -eq 99) { throw "Gitleaks encontró posibles secretos (detalle arriba, sin valores)$leftNote" }
    if ($code -ne 0) { throw "Gitleaks terminó con código $code$leftNote" }
    if ($left) { throw "No se pudo confirmar el borrado de la configuración temporal de Gitleaks: $config" }
}
Invoke-GateStep 'repo' 'env-files' {
    # Un .env real nunca se versiona, aunque alguien lo fuerce con git add -f.
    $envFiles = @(Get-GitNulList @('ls-files', '-z', '--', ':(glob)**/.env', ':(glob)**/.env.*', ':(exclude,glob)**/.env.example'))
    if ($envFiles.Count -gt 0) { throw "Archivos .env versionados: $($envFiles -join '; ')" }
}

Invoke-GateStep 'repo' 'env-examples' {
    # Un .env.example documenta qué variables hacen falta, nunca sus valores. Solo las claves
    # secretas exigen vacío o CHANGE_ME: los valores de configuración los necesita el entorno local.
    $secretKey = '(?i)(PASSWORD|PWD|TOKEN|SECRET|KEY)'
    # Se lee el índice, como en repo/secrets: es exactamente lo que entra al commit.
    $files = @(Get-GitNulList @('ls-files', '-z', '--', ':(glob)**/*.env.example'))
    $bad = @(foreach ($file in $files) {
        $content = @(git show ":$file")
        if ($LASTEXITCODE -ne 0) { throw "git show :$file terminó con código $LASTEXITCODE" }
        for ($i = 0; $i -lt $content.Count; $i++) {
            # "export CLAVE=valor" es una declaración válida en un archivo de entorno: también se revisa.
            if ($content[$i] -notmatch '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$') { continue }
            $key = $Matches[1]
            $value = $Matches[2].Trim().Trim('"', "'")
            if ($key -match $secretKey -and ($value -notin @('', 'CHANGE_ME'))) { "${file}:$($i + 1) ($key)" }
        }
    })
    # Solo archivo, línea y clave: el valor podría ser un secreto real.
    if ($bad.Count -gt 0) { throw "Claves secretas con valor en .env.example: $($bad -join '; ')" }
}

# --- Componentes

# Cada carpeta de primer nivel es un componente con sus pasos o una exclusión justificada.
# Una carpeta nueva sin decidir hace fallar repo/scopes: así ningún código llega a main sin
# que el gate lo ejecute.
$components = [ordered]@{}

$excludedFolders = @{
    '.githooks' = 'hooks de Git: se ejecutan en cada commit y push'
    '.github'   = 'CI y plantillas: los ejecuta GitHub'
    '.vscode'   = 'configuración compartida del editor'
    'docs'      = 'documentación: la cubren repo/encoding, repo/secrets y la revisión del PR'
    'scripts'   = 'el propio gate: lo ejercitan cada commit, cada push y cada PR'
}

# Un componente se registra cuando se crea, con sus pasos en este orden: compilación con
# advertencias como errores; formato y lint en modo verificación; tests, borrando antes los
# reportes viejos y leyendo los conteos de los reportes, nunca de la consola; y reglas de capas.
# Forma:
#   function Invoke-ApiGate {
#       Push-Location -LiteralPath (Join-Path $root 'api')
#       try { Invoke-GateStep 'api' 'build' { ... } }
#       finally { Pop-Location }
#   }
#   $components['api'] = { Invoke-ApiGate }

Invoke-GateStep 'repo' 'scopes' {
    # Se mira el índice, no el disco: una carpeta sin versionar no llega a main.
    $folders = @(Get-GitNulList @('ls-files', '-z') | Where-Object { $_.Contains('/') } |
        ForEach-Object { $_.Split('/')[0] } | Sort-Object -Unique)
    $orphans = @($folders | Where-Object {
        -not $components.Contains($_) -and -not $excludedFolders.ContainsKey($_) })
    if ($orphans.Count -gt 0) { throw "Carpetas sin scope ni exclusión: $($orphans -join ', ')" }
}

# Traduce -Scope a la lista de componentes que se verifican.
function Resolve-GateScope([string[]] $Requested) {
    if ($Requested -contains 'all') { return @($components.Keys) }
    if ($Requested -contains 'changed') {
        # Tres puntos: lo que cambia esta rama desde su base común con main, no lo que main
        # avanzó mientras tanto.
        $changed = @(Get-GitNulList @('diff', '--name-only', '-z', 'origin/main...HEAD'))
        # Un cambio en el gate, el CI o los hooks puede romper cualquier componente.
        if ($changed | Where-Object { $_ -match '^(scripts|\.github|\.githooks)/' }) {
            return @($components.Keys)
        }
        $folders = @($changed | ForEach-Object { ($_ -split '/')[0] } | Sort-Object -Unique)
        return @($components.Keys | Where-Object { $folders -contains $_ })
    }
    $unknown = @($Requested | Where-Object { -not $components.Contains($_) })
    if ($unknown.Count -gt 0) {
        throw "Scope desconocido: $($unknown -join ', '). Válidos: all, changed$(@($components.Keys | ForEach-Object { ", $_" }) -join '')"
    }
    return $Requested
}

$selected = @()
Invoke-GateStep 'repo' 'select' { $script:selected = @(Resolve-GateScope $Scope) }
Write-Host "--- scopes seleccionados: $(if ($selected.Count) { $selected -join ', ' } else { '(ninguno)' })"
if ($Quick) { Write-Host "--- -Quick: se omiten $($quickSkippedSteps -join ', ')" }

foreach ($name in $selected) { & $components[$name] }

# --- Evidencia: quién, dónde, sobre qué commit y con qué herramientas

# Un valor de git que falla no puede quedar vacío en la evidencia: se asigna aparte y se
# comprueba, nunca con "$(git ...)" dentro del texto.
function Get-GitValue([string[]] $GitArgs) {
    $value = git @GitArgs
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') terminó con código $LASTEXITCODE" }
    return $value
}

# Versiones de las herramientas. Cada componente agrega las suyas (SDK, linters). Una
# herramienta ausente se declara como tal; la evidencia no se cae por eso.
function Get-GateToolVersions {
    $commands = [ordered]@{
        pwsh     = { $PSVersionTable.PSVersion.ToString() }
        git      = { git --version }
        gitleaks = { gitleaks version }
    }
    foreach ($name in $commands.Keys) {
        $global:LASTEXITCODE = 0
        try {
            $text = (& $commands[$name] 2>&1 | Out-String).Trim()
            if ($LASTEXITCODE -ne 0) { $text = "no disponible (exit $LASTEXITCODE)" }
        }
        catch { $text = "no disponible ($($_.Exception.Message))" }
        "  ${name}: $text"
    }
}

# Escribe docs/evidence/sprint-NN/gate.txt también cuando el gate falla: un GATE FAILED
# registrado es evidencia, y su ausencia ocultaría un cierre incompleto.
function Write-GateEvidence([string] $Verdict) {
    $user = Get-GitValue @('config', 'user.name')
    $branch = Get-GitValue @('rev-parse', '--abbrev-ref', 'HEAD')
    $commit = Get-GitValue @('rev-parse', 'HEAD')
    # MachineName da el nombre del equipo en Windows y en Linux; COMPUTERNAME solo existe en Windows.
    $machine = [Environment]::MachineName
    # docs/evidence no cuenta: la evidencia que se está escribiendo no cambia lo que se probó.
    $dirty = (Get-GitValue @('status', '--porcelain', '--', '.', ':(exclude)docs/evidence')) -join ''
    $flags = @("-Scope $($Scope -join ',')", "-Sprint $Sprint")
    if ($Quick) { $flags += '-Quick' }
    if ($Device) { $flags += '-Device' }
    $table = $results | Format-Table Component, Step, Ok, Detail -AutoSize | Out-String -Width 4096
    $lines = @(
        "fecha: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"
        "autor: $user"
        "maquina: $machine"
        "rama: $branch"
        "commit: $commit"
        "arbol: $(if ($dirty) { 'con cambios sin commit' } else { 'limpio' })"
        "parametros: $($flags -join ' ')"
        'versiones:'
        Get-GateToolVersions
        'resultados:'
        $table.Trim()
        $results | Where-Object { -not $_.Ok } | ForEach-Object { "$($_.Component)/$($_.Step): $($_.Detail)" }
        $testCounts
        $Verdict
    )
    $dir = Join-Path $root "docs/evidence/sprint-$Sprint"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    # LF, sin espacios al final y UTF-8 sin BOM: Out-String deja CRLF en Windows.
    $normalized = ($lines -join "`n") -replace "`r`n", "`n"
    $cleanLines = @($normalized -split "`n" | ForEach-Object { $_ -replace '[ \t]+$', '' })
    $text = ($cleanLines -join "`n") + "`n"
    [System.IO.File]::WriteAllText((Join-Path $dir 'gate.txt'), $text, [System.Text.UTF8Encoding]::new($false))
}

# --- Resumen

# Sin -Width, la tabla se recorta al ancho de la consola y un detalle largo pierde justo la ruta o la causa.
$results | Format-Table Component, Step, Ok, Detail -AutoSize | Out-String -Width 4096 | Write-Host

# Cada fallo sale además completo: una tabla siempre tiene un ancho máximo (M-01 del PR #57).
$results | Where-Object { -not $_.Ok } | ForEach-Object { Write-Host "$($_.Component)/$($_.Step): $($_.Detail)" }

$testCounts | ForEach-Object { Write-Host $_ }

$failed = @($results | Where-Object { -not $_.Ok })
$verdict = if ($failed.Count -gt 0) { "GATE FAILED: $($failed[0].Component)/$($failed[0].Step)" } else { 'GATE OK' }

if (-not $NoEvidence) {
    try { Write-GateEvidence $verdict }
    catch {
        # Sin evidencia el cierre no vale: el gate falla aunque los pasos pasaran.
        Write-Host "No se pudo escribir gate.txt: $($_.Exception.Message)"
        $verdict = 'GATE FAILED: repo/evidence'
    }
}

$verdict
exit $(if ($verdict -eq 'GATE OK') { 0 } else { 1 })
