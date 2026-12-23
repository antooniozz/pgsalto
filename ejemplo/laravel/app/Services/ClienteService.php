<?php

namespace App\Services;

use App\Models\Cliente;
use Illuminate\Database\QueryException;
use Illuminate\Support\Facades\DB;

class ClienteService
{
    // Antes se usaba pg_start_backup aquí: este comentario no debe salir en el informe.
    public function borrar(Cliente $cliente): bool
    {
        try {
            return $cliente->delete();
        } catch (QueryException $e) {
            if ($e->getCode() === '23503') {
                return false;
            }
            throw $e;
        }
    }

    public function salud(): array
    {
        return DB::select('SELECT checkpoints_timed, buffers_backend FROM pg_stat_bgwriter');
    }

    public function letra(int $n): string
    {
        return chr(-$n + 256); // chr() de PHP, no de PostgreSQL
    }
}
