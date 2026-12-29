# pgsalto

[![Pruebas](https://github.com/antooniozz/pgsalto/actions/workflows/pruebas.yml/badge.svg)](https://github.com/antooniozz/pgsalto/actions/workflows/pruebas.yml)
![Python 3.11 o superior](https://img.shields.io/badge/Python-3.11%2B-3776AB?logo=python&logoColor=white)
![PostgreSQL 13 a 19](https://img.shields.io/badge/PostgreSQL-13%20a%2019-4169E1?logo=postgresql&logoColor=white)

*A command-line tool that finds what will break before a PostgreSQL major upgrade, in your database and in your code, and shows how to fix it.*

**Descubre qué se va a romper antes de subir de versión de PostgreSQL.**

pgsalto lee tu base de datos (funciones, procedimientos, triggers, vistas, índices, roles y configuración) y el código de tu proyecto. Te dice qué cambia entre tu versión y la de destino, en qué línea te afecta y cómo arreglarlo.

```text
ALTA   Las claves RESTRICT dan el error 23001 en lugar de 23503  [PG18-FK-RESTRICT-SQLSTATE]
         app/Services/ClienteService.php:17
         tienda » función tienda.borrar_cliente(p_id bigint):9
       Qué hacer: Contempla los dos códigos. En PL/pgSQL, WHEN foreign_key_violation OR restrict_violation THEN.
```

Con `--html` lo tienes en un informe para leerlo con calma o pasárselo al equipo:

![Informe del ejemplo: cada cambio con su gravedad, qué hacer y la línea afectada](docs/img/informe.png)

## Usarlo en un servidor

Es un solo archivo para Linux, que está en [Releases](https://github.com/antooniozz/pgsalto/releases). No necesita Python ni instala nada:

```shell
sudo -u postgres ./pgsalto analizar
```

Analiza **todas las bases del servidor**, sus roles, `postgresql.conf` y `pg_hba.conf`, en solo lectura. Desde otro equipo se usa como `psql`, y también respeta `PGHOST`, `PGPASSWORD`, `PGSERVICE` y `.pgpass`:

```shell
pgsalto analizar -h servidor -U postgres --a 18 --html informe.html
```

- **`-d base`** limita el análisis a una base. Se puede repetir.
- **`--detalle`** enseña todos los sitios con su código. `--json -` escribe el resultado en la salida estándar.
- **Sin superusuario** también funciona. Lo que no pueda comprobar lo dice al final.
- **Servicios gestionados** como RDS o Azure: úsalo desde tu equipo.

Funciona en distribuciones con glibc 2.17 o posterior. Está probado en CentOS 7, Rocky 8 y 9, Debian 10 y Ubuntu 18.04. En Alpine no arranca: analiza desde otro equipo. Si `/tmp` no permite ejecutar, indica otra carpeta con `TMPDIR=/ruta`.

### Plan de subida

```shell
sudo -u postgres ./pgsalto plan --html plan.html
```

Convierte el análisis en una lista de pasos para marcar: qué impide subir, qué arreglar ya, qué dejar preparado, cómo ensayar, qué hacer ese día, qué revisar después y cómo volver atrás. Los comandos llevan los datos de ese servidor: rutas, puerto, superusuario, idioma, ajustes y extensiones. **No ejecuta nada.** Sin `--html` lo escribe en Markdown.

Conoce los paquetes de Debian y Ubuntu, los de PGDG para Red Hat y Rocky, y la imagen oficial de Docker. Sus comandos se han seguido de principio a fin, vuelta atrás incluida, en Debian (14 a 19), Rocky 9 (15 a 19) y Docker (14 a 17 y 18 a 19). En Rocky, con un sustituto de `systemctl`. En otras instalaciones deja las rutas por rellenar, y en RDS, Azure y Cloud SQL remite a su consola.

### Corregir funciones con migraciones

```shell
pgsalto arreglar -h localhost -U postgres -d mibase --a 19 --repo ~/proyectos/mi-app
```

Lee las funciones y procedimientos de una base, mejor una copia de la estructura de producción, y crea en tu repositorio una migración por función. Cada una lleva `old.sql`, la original, y `new.sql`, la corregida. **Solo escribe archivos**: no los ejecuta ni hace commit.

- **Laravel** se reconoce solo. Las migraciones van a `database/migrations` y el SQL a `database/pgsalto`. En otros proyectos deja solo los `.sql`, en `pgsalto`.
- **Lo que solo funciona en la versión nueva** va aparte, para que un `migrate` normal no lo lance antes de tiempo. Tras subir: `php artisan migrate --path=database/migrations/al_subir_a_pg19`. Después puedes mover esos archivos a `database/migrations`.
- **Solo corrige lo que no admite dudas.** El resto queda en `REVISAR.md`, con su línea y qué hacer. Las vistas y los demás objetos también van ahí.
- **No pisa cambios ajenos**: en Laravel, la migración se para si la función de ese servidor no es la que se analizó.
- **Contraseñas**: si una función lleva una escrita, no crea su migración. Con `--con-claves` la incluye.

Está probado con Laravel 13 y PostgreSQL 14 y 19: desplegar, deshacer, subir y desplegar lo que quedaba. Las migraciones necesitan Laravel 8.37 o posterior.

Para compilarlo, sigue las instrucciones de `empaquetado/linux.sh`. Con Python 3.11 o posterior, también vale `pip install .`

## Por qué

`pg_upgrade --check` comprueba si los servidores son compatibles, pero no revisa tu aplicación. PostgreSQL guarda el cuerpo de muchas funciones como texto, así que un procedimiento roto puede no fallar hasta que alguien lo ejecuta.

## Qué cubre

- **Cualquier salto entre la 13 y la 19.** De 14 a 18 aplica las reglas de la 15, 16, 17 y 18.
- **172 cambios**: las 122 incompatibilidades de las secciones «Migration to Version N» de las notas oficiales, de la 14 a la 19, y 50 más que esas secciones no listan, sacadas de comparar servidores reales. 146 se detectan solas. El resto sale en el informe como lista de revisión manual.
- **Código** SQL, PHP, Java, Kotlin, Python, JavaScript, TypeScript, Go, C#, XML, scripts y archivos de configuración.

## Cuánto acierta

Medido con `pg_upgrade` de verdad: se ejecuta cada objeto antes y después de subir a la 19 y se compara con los avisos.

| Prueba | Cambios reales detectados | Falsas alarmas |
|---|---|---|
| **Examen a ciegas**: 4 bases que no se habían visto al escribir las reglas | 60 de 73 (82 %) | 4 de 96 objetos sanos |
| El mismo examen, después de corregir los fallos | 71 de 73 | 2 |
| Laboratorio: 6 bases con trampas, usadas para desarrollar las reglas | 190 de 208 | 5 de 152 |

La cifra que mejor anticipa tu caso es la primera. Un hallazgo cuenta como acierto si señala el objeto que cambia. Las bases y el banco de pruebas están en `laboratorio`.

También se ha probado con dos proyectos reales en PostgreSQL 16, contrastados con un PostgreSQL 19:

| Proyecto | Funciones | Dejan de funcionar | Detectadas |
|---|---|---|---|
| [LedgerSMB](https://github.com/ledgersmb/LedgerSMB) | 490 | 0 | 0, sin falsas alarmas en ellas |
| Consultas de [pgwatch2](https://github.com/cybertec-postgresql/pgwatch2) convertidas en funciones | 57 | 6 | 6 |

En la primera pasada detectó 4 de las 6 de pgwatch2. Las otras dos usaban columnas eliminadas que las notas no listan como incompatibles. Por eso ahora el catálogo se contrasta con lo que desaparece de verdad entre servidores (`tests/desaparecidos.txt`). Es una muestra pequeña: no garantiza el mismo acierto en tu proyecto.

## Probarlo con el ejemplo

Necesitas Python 3.11 o posterior y Docker.

```shell
pip install -e .
docker compose up -d
pgsalto analizar --bd postgresql://postgres:ejemplo@127.0.0.1:55414/tienda --codigo ejemplo/laravel --a 18 --html informe.html
```

## Comandos

| Comando | Qué hace |
|---|---|
| `pgsalto analizar` | Analiza un servidor completo, una base, el código o ambos |
| `pgsalto plan` | Crea la guía para subir un servidor, con sus comandos |
| `pgsalto arreglar` | Crea en tu repositorio las migraciones que corrigen funciones y procedimientos |
| `pgsalto probar` | Carga tu esquema, sin datos, en la versión actual y en la de destino con Docker, y enseña los errores nuevos |
| `pgsalto estado` | Enseña cuánto falta |
| `pgsalto marcar` | Marca un hallazgo como ignorado, corregido o falso positivo |
| `pgsalto cambios` | Lista los cambios entre dos versiones |

Usa `PGSALTO_BD` y `PGSALTO_SEGUIMIENTO` para no escribir contraseñas en la línea de comandos.

### Seguimiento

Con `--seguimiento` guarda el progreso en PostgreSQL. Lo que desaparece en el siguiente análisis pasa a corregido, y si vuelve se reabre. Cada hallazgo conserva su identidad aunque el código cambie de línea.

### Integración continua

`--fallar-en alta` devuelve 1 si queda algo pendiente de esa gravedad.

## Seguridad

- **No ejecuta código de tus bases**: solo busca funciones en el catálogo del sistema.
- La base analizada se abre en **solo lectura**, con un máximo de 60 segundos por consulta y 5 de espera si algo está bloqueado.
- `probar` no copia datos, solo el esquema. Lo carga en dos contenedores temporales que borra al terminar.
- El informe incluye fragmentos de tu código y nombres de tus objetos. Tacha las contraseñas que reconoce por su nombre (`password`, `secret`, `v_clave :=`...), pero revísalo antes de compartirlo.

## Añadir reglas

Cada versión es un archivo en `src/pgsalto/catalogo`:

```yaml
- id: PG17-PROGRESO-VACUUM
  titulo: Cambian columnas de pg_stat_progress_vacuum
  cambio: max_dead_tuples pasa a max_dead_tuple_bytes.
  arreglo: Cambia los nombres.
  gravedad: alta
  confianza: segura
  detectar:
    - patron: '\b(max_dead_tuples|num_dead_tuples)\b'
```

También puede detectar con `consulta` (SQL sobre la base) o `parametro` (configuración eliminada). `cuando` dice en qué momento del plan se arregla: `antes` (por defecto), `bloquea` si impide subir, `a_la_vez` si el arreglo solo funciona en la versión nueva, o `despues`. `sustituir` da el cambio que `arreglar` puede hacer solo, si no altera lo que hace el código. Añade a `tests/casos.yaml` un texto que deba detectar y otro que no.

## Límites

- Analiza texto con un separador de código, comentarios y cadenas. No es un analizador completo de SQL.
- Une los textos partidos (`'SELECT ' || '...'`), pero no el SQL montado con variables.
- No cubre extensiones de terceros ni cambios de rendimiento.
- `probar` encuentra lo que deja de existir o de compilar. No ve cambios de comportamiento, como un código de error distinto.
- No sustituye a probar la actualización con una copia de tus datos.

## Cómo está hecho

- **Reglas separadas del código:** los 172 cambios están descritos en YAML. Añadir una versión de PostgreSQL es añadir un archivo.
- **Solo lectura:** analiza el servidor con límites de tiempo y no ejecuta ningún cambio.
- **Medido con actualizaciones reales:** detectó 60 de 73 cambios (82 %) en bases que no se habían usado para escribir las reglas.
- **Más de 700 pruebas automáticas,** también contra PostgreSQL de verdad, con cada cambio.
- **Un solo archivo para Linux:** se publica con cada versión y no hay que instalar nada más.

| Parte | Herramientas |
|---|---|
| Programa | Python, psycopg, Jinja2, YAML |
| Base de datos | PostgreSQL, PL/pgSQL, `pg_upgrade` |
| Pruebas | pytest, Ruff, Docker Compose |
| Publicación | GitHub Actions, PyInstaller, binarios para x86_64 y ARM |

## Desarrollo

Cómo está organizado el código y por qué: [docs/ARQUITECTURA.md](docs/ARQUITECTURA.md).

```shell
pip install -e '.[dev]'
pytest
```

Las pruebas con base de datos se activan con `PGSALTO_PRUEBA_BD` y `PGSALTO_PRUEBA_SEGUIMIENTO`. Los valores están en `.github/workflows/pruebas.yml`.

## Licencia

[MIT](LICENSE): puedes usarlo, modificarlo y compartirlo, también en el trabajo, si mantienes el aviso de autoría.
