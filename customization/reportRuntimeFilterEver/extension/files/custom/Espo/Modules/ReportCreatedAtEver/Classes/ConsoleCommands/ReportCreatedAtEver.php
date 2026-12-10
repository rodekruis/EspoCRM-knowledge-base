<?php

namespace Espo\Modules\ReportCreatedAtEver\Classes\ConsoleCommands;

use Espo\Core\Console\Command;
use Espo\Core\Console\Command\Params;
use Espo\Core\Console\IO;
use Espo\Modules\ReportCreatedAtEver\Tools\DashletMigrator;

/**
 * Usage: php command.php report-created-at-ever [--dry-run]
 */
class ReportCreatedAtEver implements Command
{
    public function __construct(private DashletMigrator $migrator) {}

    public function run(Params $params, IO $io): void
    {
        foreach ($this->migrator->run($params->hasFlag('dryRun')) as $line) {
            $io->writeLine($line);
        }
    }
}
