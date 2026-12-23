#!/bin/sh
# initdb solo en este comentario
psql --single-transaction -f datos.sql tienda
initdb -D /var/lib/postgresql/18
