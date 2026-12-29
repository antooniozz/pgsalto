# pgsalto

[![Pruebas](https://github.com/antooniozz/pgsalto/actions/workflows/pruebas.yml/badge.svg)](https://github.com/antooniozz/pgsalto/actions/workflows/pruebas.yml)
![Python 3.11 o superior](https://img.shields.io/badge/Python-3.11%2B-3776AB?logo=python&logoColor=white)
![PostgreSQL 13 a 19](https://img.shields.io/badge/PostgreSQL-13%20a%2019-4169E1?logo=postgresql&logoColor=white)

*A command-line tool that finds what will break before a PostgreSQL major upgrade, in your database and in your code, and shows how to fix it.*

Cuando subes de versión PostgreSQL, el servidor puede arrancar sin quejarse y aun así tener funciones rotas que nadie nota hasta que se ejecutan. pgsalto las busca antes de que subas.

Lee tu base de datos (funciones, procedimientos, triggers, vistas, índices, roles y configuración) y el código de tu proyecto. Después te dice qué cambia entre tu versión y la de destino, en qué línea te afecta y cómo arreglarlo:

```text
ALTA   Las claves RESTRICT dan el error 23001 en lugar de 23503  [PG18-FK-RESTRICT-SQLSTATE]
         app/Services/ClienteService.php:17
         tienda » función tienda.borrar_cliente(p_id bigint):9
       Qué hacer: Contempla los dos códigos. En PL/pgSQL, WHEN foreign_key_violation OR restrict_violation THEN.
```

Con `--html` saca un informe para leerlo con calma o pasárselo a tu equipo:

![Informe del ejemplo: cada cambio con su gravedad, qué hacer y la línea afectada](docs/img/informe.png)

## Usarlo en un servidor

Descarga el archivo para Linux de [Releases](https://github.com/antooniozz/pgsalto/releases) y ejecútalo. No hace falta tener Python ni instalar nada:

```shell
sudo -u postgres ./pgsalto analizar
```

Analiza todas las bases del servidor, sus roles, `postgresql.conf` y `pg_hba.conf`, siempre en solo lectura. Desde otro equipo se usa igual que `psql`, y también respeta `PGHOST`, `PGPASSWORD`, `PGSERVICE` y `.pgpass`:

```shell
pgsalto analizar -h servidor -U postgres --a 18 --html informe.html
```

Si solo te interesa una base, indícala con `-d base` (se puede repetir). `--detalle` enseña todos los sitios con su código y `--json -` escribe el resultado en la salida estándar.

También funciona sin superusuario. Al final te dice lo que no ha podido comprobar. Para servicios gestionados como RDS o Azure, ejecútalo desde tu equipo.

Necesita una distribución con glibc 2.17 o posterior, y está probado en CentOS 7, Rocky 8 y 9, Debian 10 y Ubuntu 18.04. En Alpine no arranca, así que analiza desde otro equipo. Si `/tmp` no permite ejecutar, indica otra carpeta con `TMPDIR=/ruta`.

### Plan de subida

```shell
sudo -u postgres ./pgsalto plan --html plan.html
```

Convierte el análisis en una lista de pasos para ir marcando. Empieza por lo que impide subir y lo que ya puedes arreglar, sigue con el ensayo y el día de la subida, y termina con lo que hay que revisar después y cómo volver atrás. Los comandos ya llevan los datos de ese servidor: rutas, puerto, superusuario, idioma, ajustes y extensiones.

pgsalto no ejecuta ninguno de esos pasos, solo los escribe. Sin `--html` salen en Markdown.

Conoce los paquetes de Debian y Ubuntu, los de PGDG para Red Hat y Rocky, y la imagen oficial de Docker. Los comandos se han seguido de principio a fin, vuelta atrás incluida, en Debian (14 a 19), Rocky 9 (15 a 19) y Docker (14 a 17 y 18 a 19). En Rocky se usó un sustituto de `systemctl`. En otras instalaciones deja las rutas por rellenar, y en RDS, Azure y Cloud SQL te manda a su consola.

### Corregir funciones con migraciones

```shell
pgsalto arreglar -h localhost -U postgres -d mibase --a 19 --repo ~/proyectos/mi-app
```

Lee las funciones y procedimientos de una base, mejor si es una copia de la estructura de producción, y crea en tu repositorio una migración por función. Cada una lleva la original en `old.sql` y la corregida en `new.sql`. Solo escribe archivos: ni los ejecuta ni hace commit.

Si el proyecto es Laravel lo reconoce solo y deja las migraciones en `database/migrations` y el SQL en `database/pgsalto`. En los demás crea solo los `.sql`, en la carpeta `pgsalto`.

Algunas correcciones solo funcionan en la versión nueva. Esas van aparte, para que un `migrate` normal no las lance antes de tiempo. Cuando hayas subido, ejecuta `php artisan migrate --path=database/migrations/al_subir_a_pg19` y luego, si quieres, mueve esos archivos a `database/migrations`.

Corrige únicamente lo que no admite dudas. Lo demás queda en `REVISAR.md` con su línea y qué hacer, y ahí van también las vistas y el resto de objetos.

Dos precauciones más:

- En Laravel, la migración se para si la función de ese servidor no es la que se analizó. Así no pisa cambios de otra persona.
- Si una función lleva una contraseña escrita, no crea su migración. Con `--con-claves` sí la incluye.

Está probado con Laravel 13 y PostgreSQL 14 y 19: desplegar, deshacer, subir y desplegar lo que quedaba. Las migraciones necesitan Laravel 8.37 o posterior.

Para compilarlo, sigue las instrucciones de `empaquetado/linux.sh`. Con Python 3.11 o posterior, también vale `pip install .`

## Por qué

`pg_upgrade --check` te dice si los dos servidores son compatibles, pero no mira tu aplicación. Y PostgreSQL guarda el cuerpo de muchas funciones como texto, sin revisarlo al subir. Un procedimiento puede llevar meses roto y que te enteres el día que alguien lo ejecuta.

## Qué cubre

Sirve para cualquier salto entre la 13 y la 19. Si vas de la 14 a la 18, por ejemplo, aplica las reglas de la 15, 16, 17 y 18.

Conoce 172 cambios. De ellos, 122 son las incompatibilidades que PostgreSQL lista en sus notas oficiales, en las secciones «Migration to Version N» de la 14 a la 19. Los otros 50 no aparecen ahí y salieron de comparar servidores reales. 146 los detecta solo, y el resto va en el informe como lista para revisar a mano.

En el código mira SQL, PHP, Java, Kotlin, Python, JavaScript, TypeScript, Go, C#, XML, scripts y archivos de configuración.

## Cuánto acierta

Para medirlo se sube una base a la 19 con `pg_upgrade`, se ejecuta cada objeto antes y después, y se compara lo que ha cambiado con lo que pgsalto había avisado.

| Prueba | Cambios reales detectados | Falsas alarmas |
|---|---|---|
| Examen a ciegas: 4 bases que no se habían visto al escribir las reglas | 60 de 73 (82 %) | 4 de 96 objetos sanos |
| El mismo examen, después de corregir los fallos | 71 de 73 | 2 |
| Laboratorio: 6 bases con trampas, usadas para desarrollar las reglas | 190 de 208 | 5 de 152 |

Fíjate en la primera fila, que es la que más se parecerá a tu caso. Un aviso cuenta como acierto si señala el objeto que cambia. Las bases y el banco de pruebas están en `laboratorio`.

También está probado con dos proyectos reales en PostgreSQL 16, comparándolos con un PostgreSQL 19:

| Proyecto | Funciones | Dejan de funcionar | Detectadas |
|---|---|---|---|
| [LedgerSMB](https://github.com/ledgersmb/LedgerSMB) | 490 | 0 | 0, sin falsas alarmas en ellas |
| Consultas de [pgwatch2](https://github.com/cybertec-postgresql/pgwatch2) convertidas en funciones | 57 | 6 | 6 |

Con pgwatch2 la primera pasada solo detectó 4 de las 6. Las otras dos usaban columnas eliminadas que las notas no listan como incompatibles. Por eso ahora las reglas se contrastan también con lo que desaparece de verdad entre un servidor y otro (`tests/desaparecidos.txt`). La muestra es pequeña y no garantiza el mismo acierto en tu proyecto.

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

Para no escribir contraseñas en la línea de comandos, usa las variables `PGSALTO_BD` y `PGSALTO_SEGUIMIENTO`.

### Seguimiento

Con `--seguimiento` guarda el progreso en PostgreSQL. Si un hallazgo ya no aparece en el siguiente análisis lo da por corregido, y si vuelve lo reabre. Los reconoce aunque el código haya cambiado de línea.

### Integración continua

Con `--fallar-en alta` el comando devuelve 1 si queda algo pendiente de esa gravedad.

## Seguridad

pgsalto abre la base en solo lectura y no ejecuta código que haya en ella, porque solo busca funciones en el catálogo del sistema. Cada consulta tiene un máximo de 60 segundos, y espera 5 como mucho si algo está bloqueado.

`probar` copia el esquema, nunca los datos. Lo carga en dos contenedores temporales que borra al terminar.

Ten cuidado con el informe: incluye trozos de tu código y nombres de tus objetos. Tacha las contraseñas que reconoce por su nombre (`password`, `secret`, `v_clave :=`...), pero revísalo antes de compartirlo.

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

Además de `patron`, una regla puede detectar con `consulta` (SQL sobre la base) o con `parametro` (configuración eliminada).

`cuando` dice en qué momento del plan se arregla:

| Valor | Cuándo |
|---|---|
| `antes` | Antes de subir. Es el valor por defecto |
| `bloquea` | Antes de subir, porque lo impide |
| `a_la_vez` | El arreglo solo funciona en la versión nueva |
| `despues` | Después de subir |

En `sustituir` va el cambio que `arreglar` puede hacer solo, siempre que no altere lo que hace el código. Al terminar, añade a `tests/casos.yaml` un texto que deba detectar y otro que no.

## Límites

pgsalto no entiende SQL entero. Separa el código de los comentarios y las cadenas, y busca ahí. Une los textos partidos (`'SELECT ' || '...'`), pero no puede seguir el SQL que se monta con variables.

`probar` encuentra lo que deja de existir o de compilar. Un cambio de comportamiento, como un código de error distinto, se le escapa.

Las extensiones de terceros y los cambios de rendimiento quedan fuera. Y en cualquier caso, ensaya la subida con una copia de tus datos antes de hacerla de verdad.

## Cómo está hecho

Los 172 cambios están escritos en YAML, separados del código, así que para cubrir una versión nueva de PostgreSQL basta con añadir un archivo.

Tiene más de 700 pruebas automáticas que se pasan con cada cambio, algunas contra PostgreSQL de verdad. Con cada versión se publica también el archivo único para Linux.

| Parte | Herramientas |
|---|---|
| Programa | Python, psycopg, Jinja2, YAML |
| Base de datos | PostgreSQL, PL/pgSQL, `pg_upgrade` |
| Pruebas | pytest, Ruff, Docker Compose |
| Publicación | GitHub Actions, PyInstaller, binarios para x86_64 y ARM |

## Desarrollo

En [docs/ARQUITECTURA.md](docs/ARQUITECTURA.md) cuento cómo está organizado el código y por qué.

```shell
pip install -e '.[dev]'
pytest
```

Para activar las pruebas con base de datos, define `PGSALTO_PRUEBA_BD` y `PGSALTO_PRUEBA_SEGUIMIENTO`. Los valores que usa GitHub están en `.github/workflows/pruebas.yml`.

## Licencia

[MIT](LICENSE): puedes usarlo, modificarlo y compartirlo, también en el trabajo, si mantienes el aviso de autoría.
