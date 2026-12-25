# Cómo se trabaja en sandbox

Contrato del repositorio. Lo que pide este documento, el repositorio lo hace cumplir: el gate en cada commit, push y PR, las reglas de `main` y las plantillas.

## Flujo de una tarjeta

1. **Toma la tarjeta** y muévela a **In Progress**. Máximo 1 tarjeta en **In Progress**; una tarjeta en **Testing** no cuenta, así que mientras espera su revisión se puede tomar la siguiente.
2. **Crea la rama** desde `main` actualizado:

   ```powershell
   git switch main
   git pull --ff-only
   git switch -c <tipo>/<número>-<slug>
   ```

   Ejemplo: `feat/12-cart-add-item`.

3. **Trabaja en ciclos cortos:** un test que falla → commit `test(...)` → el código mínimo que lo pasa → commit `feat(...)` → la mejora con los tests en verde → commit `refactor(...)`.
4. **Push y PR** con la plantilla. La tarjeta pasa a **Testing**.
5. **Revisión y fusión**, como se describe abajo. Al fusionar, la tarjeta pasa a **Complete**.

## Revisión y fusión

1. **Autorrevisión:** relee el diff completo en GitHub antes de pedir la revisión.
2. El gate local y el CI pasan sobre el HEAD exacto del PR.
3. Se pide una revisión independiente de IA en un chat nuevo, sin el contexto de desarrollo.
4. Si pide cambios: commits nuevos en la misma rama, sin `--amend` ni `push -f`, y re-revisión en el mismo chat del revisor con el diff incremental.
5. El dictamen se publica en el PR, titulado con el SHA completo (40 caracteres) del HEAD revisado.
6. Se fusiona con merge commit solo con las tres condiciones: dictamen favorable sobre ese SHA, CI en verde sobre ese mismo SHA y autorización expresa. GitHub no permite aprobar el propio PR: la autoaprobación nativa nunca se usa.
7. La rama se conserva al fusionar, en local y en el remoto; su historia también queda en el merge commit.

## Mantener la copia al día

Cuando se fusiona un PR, `main` cambia en GitHub, pero la copia local no se entera sola:

```powershell
git switch main
git pull --ff-only
```

Si una rama necesita lo nuevo de `main`: `git fetch origin` y, desde la rama, `git merge origin/main`. Nunca `rebase` ni `push -f`: reescriben una historia que ya se revisó.

## Ramas

- `main` está protegida: nadie hace push directo.
- Tipos: `feat`, `fix`, `refactor`, `test`, `docs`, `chore`, `build`, `ci`, `spike`.
- Una tarjeta = una rama = un PR. Si una rama vive más de 3 días, la tarjeta se divide.
- Las ramas `spike/...` son experimentos: nunca se fusionan; lo aprendido vuelve como test.

## Commits

Conventional Commits en inglés, con el componente como scope, y la tarjeta en el cuerpo:

```text
feat(api): add product listing endpoint

Refs #12
```

Los componentes son las carpetas de primer nivel con scope en el gate (`docs/ARCHITECTURE.md`).

Ritual: `git status --short` → `git add <rutas>` → `git status --short` → `git commit` → `git status --short` vacío. Nunca `git add .` sin revisar antes.

## Tests

- El nombre es una frase del comportamiento: `An_order_without_items_is_rejected`, `test('a cart rejects a zero quantity', ...)`, `test_duplicate_positions_are_discarded`.
- Arrange, Act y Assert separados por una línea en blanco.
- Una conducta por test, sin `if` ni `for`.
- Las unitarias no usan red, reloj real ni datos reales.

## Gate

- **Antes de cada commit**, el hook corre `Gate.ps1 -Quick -NoEvidence`: compila y verifica formato, lint, capas y secretos, sin tests ni contenedores.
- **Gitleaks** busca secretos: en el commit revisa lo preparado; en el push y en el CI, cada commit de la rama y lo que se agrega al resolver un merge (necesita Git 2.35 o superior). Un merge de tres o más ramas a la vez se rechaza, porque Git no muestra su contenido completo: se unen de una en una. Se instala una vez con `winget install --id Gitleaks.Gitleaks --exact --version 8.30.1`. Si encuentra algo, no se salta: un secreto que llegó a un commit se rota, aunque se borre después.
- **Antes de cada push**, el hook corre todos los pasos de los componentes que cambiaron (`-Scope changed -NoEvidence`).
- **A mano, sin dejar evidencia:** `pwsh -NoProfile -File scripts/Gate.ps1 -Scope <componente> -NoEvidence`.
- **Cierre de sprint:** `pwsh -NoProfile -File scripts/Gate.ps1 -Scope all -Sprint NN`, que escribe `docs/evidence/sprint-NN/gate.txt`.
- **`gate.txt` registra a propósito quién y dónde:** el `user.name` de Git y el nombre del equipo. Es la trazabilidad del cierre y la única excepción a la regla de no poner datos personales en la evidencia. Quien no quiera publicarlos usa un `user.name` y un nombre de equipo neutros.
- Nunca `--no-verify`.

## Tablero

| Columna | Significado |
| --- | --- |
| **Ice Box** | Pendiente. También lo opcional, que no se promete. |
| **Emergency** | Urgencias (ver abajo). Máximo una. |
| **In Progress** | Rama creada y trabajo en curso. |
| **Testing** | PR abierto que espera el gate y la revisión. Con cambios pedidos, la tarjeta vuelve a In Progress. |
| **Complete** | Fusionado en `main` y cumple la Definition of Done. |

**Emergency** solo si: producción está caída, se filtró un secreto, algo bloquea **hoy** todo el avance planificado, o una entrega o demostración en menos de 48 horas está en riesgo. Todo lo demás va al Ice Box.

Toda tarjeta nueva entra al tablero con **Componente**, **Track** y **Sprint**. Una issue fuera del tablero no existe para el proyecto.

## Definition of Done

- PR fusionado con merge commit y gate en verde.
- El ciclo test → feat visible en los commits.
- Criterios de aceptación cumplidos, con evidencia en el PR.
- Documentación del componente actualizada.
- La pregunta de defensa de la tarjeta tiene respuesta.
- Las tarjetas que no cambian el repositorio (por ejemplo, preparar el entorno) se aceptan con la evidencia pegada en la tarjeta, sin PR.

## Secretos

- Nunca en el repositorio, en tarjetas, en PR ni en capturas.
- Los `.env` locales nunca se suben. En un `.env.example`, las claves secretas (con `PASSWORD`, `PWD`, `TOKEN`, `SECRET` o `KEY` en el nombre) van vacías o con `CHANGE_ME`; las de configuración pueden llevar su valor.
- Una cuenta propia en cada sistema, nunca un administrador compartido; cada servicio usa su propio usuario técnico con mínimo privilegio.

## Idioma y comentarios

- Código, ramas, commits y títulos de PR, en inglés. Comentarios, documentación y tarjetas, en español.
- Los comentarios explican **por qué** (decisión, restricción, defecto corregido), nunca qué hace una línea obvia.

## Reglas de `main`

- `main` solo cambia por PR, con el check `gate` en verde y sin bypass para nadie, tampoco para el administrador. Sin push directo ni force push.
- Aprobaciones requeridas en GitHub: 0. La revisión la cumple el dictamen de la revisión independiente de IA publicado en el PR.
- Si el plan de GitHub no permite reglas en el servidor, se aplican por disciplina con los hooks y el riesgo queda registrado en `docs/PLAN.md`.
- Los hooks de `.githooks/` ejecutan el gate antes de cada commit y bloquean el push a `main`. Se activan una vez por clon: `git config core.hooksPath .githooks`.

## Entorno

Ver `docs/RUNBOOK.md`. Se trabaja con PowerShell 7 (`pwsh`); los bloques de varias líneas se pegan envueltos en `& { ... }`.
