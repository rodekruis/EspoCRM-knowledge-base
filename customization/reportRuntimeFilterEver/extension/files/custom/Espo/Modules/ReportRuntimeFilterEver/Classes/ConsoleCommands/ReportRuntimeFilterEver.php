<?php

namespace Espo\Modules\ReportRuntimeFilterEver\Classes\ConsoleCommands;

use Espo\Core\Console\Command;
use Espo\Core\Console\Command\Params;
use Espo\Core\Console\IO;
use Espo\Modules\ReportRuntimeFilterEver\Tools\DashletMigrator;

/**
 * Usage: php command.php report-runtime-filter-ever [--dry-run]
 */
class ReportRuntimeFilterEver implements Command
{
    public function __construct(private DashletMigrator $migrator) {}

    public function run(Params $params, IO $io): void
    {
        foreach ($this->migrator->run($params->hasFlag('dryRun')) as $line) {
            $io->writeLine($line);
        }
    }
}
