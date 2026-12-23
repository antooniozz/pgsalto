"""Guarda el progreso en PostgreSQL: qué queda pendiente, corregido, ignorado o es falso positivo."""

from __future__ import annotations

from importlib.resources import files

import psycopg

from .modelos import SEPARADOR, ErrorPgsalto, Resultado

ESTADOS = ("pendiente", "corregido", "ignorado", "falso_positivo")


class Seguimiento:
    def __init__(self, dsn: str):
        try:
            self.con = psycopg.connect(dsn, connect_timeout=10, application_name="pgsalto")
        except psycopg.Error as e:
            raise ErrorPgsalto(f"No se pudo conectar a la base de seguimiento: {e}") from e
        self.con.execute("set client_min_messages = warning")
        self.con.execute((files("pgsalto") / "seguimiento.sql").read_text(encoding="utf-8"))
        self.con.commit()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.con.close()

    def _proyecto(self, nombre: str) -> int:
        fila = self.con.execute("select id from pgsalto.proyectos where nombre = %s", (nombre,)).fetchone()
        if not fila:
            raise ErrorPgsalto(f"No hay ningún análisis guardado del proyecto «{nombre}».")
        return fila[0]

    def guardar(self, nombre: str, res: Resultado) -> dict[str, int]:
        """Actualiza el estado y lo copia a cada hallazgo. Devuelve cuántos hay nuevos, corregidos y reabiertos."""
        with self.con.transaction():
            pid = self.con.execute(
                "insert into pgsalto.proyectos (nombre) values (%s) "
                "on conflict (nombre) do update set nombre = excluded.nombre returning id",
                (nombre,),
            ).fetchone()[0]
            self.con.execute(
                "insert into pgsalto.analisis (proyecto_id, de, a, origenes, total) values (%s, %s, %s, %s, %s)",
                (pid, res.de, res.a, sorted(res.origenes), len(res.hallazgos)),
            )
            antes = {
                huella: (estado, nota)
                for huella, estado, nota in self.con.execute(
                    "select huella, estado, nota from pgsalto.hallazgos where proyecto_id = %s", (pid,)
                )
            }
            cuenta = {"nuevos": 0, "corregidos": 0, "reabiertos": 0}
            for h in res.hallazgos:
                estado, h.nota = antes.get(h.huella, ("nuevo", ""))
                cuenta["nuevos"] += estado == "nuevo"
                cuenta["reabiertos"] += estado == "corregido"
                h.estado = "pendiente" if estado in ("nuevo", "corregido") else estado
                self.con.execute(
                    """
                    insert into pgsalto.hallazgos
                      (proyecto_id, huella, regla, version, gravedad, origen, lugar, linea, fragmento)
                    values (%s, %s, %s, %s, %s, %s, %s, %s, %s)
                    on conflict (proyecto_id, huella) do update
                      set linea = excluded.linea, gravedad = excluded.gravedad, estado = %s, visto_ultimo = now()
                    """,
                    (pid, h.huella, h.regla.id, h.regla.version, h.regla.gravedad, h.origen, h.lugar, h.linea,
                     h.fragmento, h.estado),
                )  # fmt: skip
            # Solo se da por corregido lo que este análisis ha podido volver a mirar.
            sin_mirar = {r.id for r, _ in res.no_comprobadas if r}
            miradas = [r.id for r in res.reglas if r.id not in sin_mirar]
            cuenta["corregidos"] = self.con.execute(
                """
                update pgsalto.hallazgos set estado = 'corregido'
                where proyecto_id = %s and estado = 'pendiente' and origen = any(%s) and regla = any(%s)
                  and huella <> all(%s) and lugar <> all(%s)
                  and (position(%s in lugar) = 0 or split_part(lugar, %s, 1) = any(%s))
                """,
                (pid, sorted(res.origenes), miradas, [h.huella for h in res.hallazgos], list(res.no_leidos),
                 SEPARADOR, SEPARADOR, res.bases),
            ).rowcount  # fmt: skip
        return cuenta

    def marcar(self, nombre: str, huella: str, estado: str, nota: str) -> str:
        with self.con.transaction():
            fila = self.con.execute(
                "update pgsalto.hallazgos set estado = %s, nota = %s where proyecto_id = %s and huella = %s "
                "returning lugar",
                (estado, nota, self._proyecto(nombre), huella),
            ).fetchone()
        if not fila:
            raise ErrorPgsalto(f"No existe el hallazgo {huella} en «{nombre}».")
        return fila[0]

    def progreso(self, nombre: str) -> tuple[dict[str, int], list[tuple]]:
        pid = self._proyecto(nombre)
        cuenta = dict.fromkeys(ESTADOS, 0) | dict(
            self.con.execute(
                "select estado, count(*) from pgsalto.hallazgos where proyecto_id = %s group by estado", (pid,)
            ).fetchall()
        )
        pendientes = self.con.execute(
            """
            select huella, gravedad, regla, lugar, linea from pgsalto.hallazgos
            where proyecto_id = %s and estado = 'pendiente'
            order by array_position(array['alta', 'media', 'baja', 'info'], gravedad), regla, lugar, linea
            """,
            (pid,),
        ).fetchall()
        return cuenta, pendientes
