<?php

use Espo\Core\Container;
use Espo\Core\InjectableFactory;
use Espo\Core\Utils\Config;
use Espo\Core\Utils\Config\ConfigWriter;
use Espo\Core\Utils\Log;
use Espo\Modules\ReportRuntimeFilterEver\Tools\DashletMigrator;

class AfterInstall
{
    // Set after the first install, so upgrades/reinstalls don't undo choices users made later.
    private const DONE_PARAM = 'reportRuntimeFilterEverMigrated';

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

        $container->getByClass(Log::class)->info('Report Runtime Filter Ever: ' . implode(' ', $lines));
    }
}
