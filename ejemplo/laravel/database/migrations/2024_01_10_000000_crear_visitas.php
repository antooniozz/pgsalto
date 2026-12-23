<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Support\Facades\DB;

return new class extends Migration
{
    public function up(): void
    {
        DB::statement(<<<'SQL'
            CREATE UNLOGGED TABLE visitas (id bigint, dia date)
            PARTITION BY RANGE (dia)
        SQL);
    }

    public function down(): void
    {
        DB::statement('DROP TABLE visitas');
    }
};
