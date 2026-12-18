<?php

use Espo\Core\Container;
use Espo\Core\InjectableFactory;
use Espo\Core\Utils\Config;
use Espo\Core\Utils\Config\ConfigWriter;
use Espo\Core\Utils\Log;
use Espo\Modules\ReportRuntimeFilterAll\Tools\DashletMigrator;

class AfterInstall
{
    // Set after migration, so later reinstalls/upgrades do not reset users' choices.
    private const DONE_PARAM = 'reportRuntimeFilterAllMigratedV2';

    public function run(Container $container): void
    {
        if ($container->getByClass(Config::class)->get(self::DONE_PARAM)) {
            return;
        }

        $factory = $container->getByClass(InjectableFactory::class);

        $lines = $factory->create(DashletMigrator::class)->run();

        $configWriter = $factory->create(ConfigWriter::class);
        $configWriter->set(self::DONE_PARAM, true);
        $configWriter->save();

        $container->getByClass(Log::class)->info('Report Runtime Filter All: ' . implode(' ', $lines));
    }
}
