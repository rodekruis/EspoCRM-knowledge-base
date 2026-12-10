<?php

namespace Espo\Modules\ReportRuntimeFilterAll\Tools;

use Espo\Core\Utils\Config;
use Espo\Core\Utils\Config\ConfigWriter;
use Espo\Core\Utils\Json;
use Espo\Entities\DashboardTemplate;
use Espo\Entities\Portal;
use Espo\Entities\Preferences;
use Espo\ORM\Entity;
use Espo\ORM\EntityManager;
use Espo\ORM\Name\Attribute;
use stdClass;

/**
 * Changes runtime filters of Report dashlets from "Current Year" to "All" (null, no filter) in every stored
 * dashboard: users' own dashboards, dashboard templates, portal dashboards and the default dashboard for new users.
 */
class DashletMigrator
{
    public function __construct(
        private EntityManager $entityManager,
        private Config $config,
        private ConfigWriter $configWriter,
    ) {}

    /**
     * @return string[] Report lines; the last one contains the total.
     */
    public function run(bool $dryRun = false): array
    {
        $lines = [];
        $total = 0;

        foreach ($this->getPreferencesIdList() as $id) {
            $preferences = $this->entityManager->getEntityById(Preferences::ENTITY_TYPE, $id);

            if ($preferences) {
                $total += $this->processEntity($preferences, "User preferences $id", $dryRun, $lines);
            }
        }

        foreach ([DashboardTemplate::ENTITY_TYPE, Portal::ENTITY_TYPE] as $entityType) {
            foreach ($this->entityManager->getRDBRepository($entityType)->find() as $entity) {
                $total += $this->processEntity($entity, "$entityType {$entity->getId()}", $dryRun, $lines);
            }
        }

        $count = 0;
        $default = $this->migrate($this->config->get('dashletsOptions'), $count);

        if ($count) {
            $lines[] = "Default dashboard (Settings): $count filter(s).";

            if (!$dryRun) {
                $this->configWriter->set('dashletsOptions', $default);
                $this->configWriter->save();
            }

            $total += $count;
        }

        $lines[] = ($dryRun ? "Dry run, nothing saved. Would change: " : "Changed: ") . "$total filter(s).";

        return $lines;
    }

    /**
     * @return string[]
     */
    private function getPreferencesIdList(): array
    {
        $query = $this->entityManager->getQueryBuilder()
            ->select()
            ->from(Preferences::ENTITY_TYPE)
            ->select([Attribute::ID])
            ->build();

        $sth = $this->entityManager->getQueryExecutor()->execute($query);

        $idList = [];

        while ($row = $sth->fetch()) {
            $idList[] = $row[Attribute::ID];
        }

        return $idList;
    }

    /**
     * @param string[] $lines
     */
    private function processEntity(Entity $entity, string $label, bool $dryRun, array &$lines): int
    {
        $count = 0;
        $options = $this->migrate($entity->get('dashletsOptions'), $count);

        if (!$count) {
            return 0;
        }

        $lines[] = "$label: $count filter(s).";

        if (!$dryRun) {
            $entity->set('dashletsOptions', $options);
            $this->entityManager->saveEntity($entity);
        }

        return $count;
    }

    /**
     * Returns a changed copy of the dashlet options, in the same form (object or array) as given.
     */
    private function migrate(mixed $dashletsOptions, int &$count): mixed
    {
        if (!$dashletsOptions instanceof stdClass && !is_array($dashletsOptions)) {
            return $dashletsOptions;
        }

        $data = Json::decode(Json::encode($dashletsOptions));

        if (!$data instanceof stdClass) {
            return $dashletsOptions;
        }

        foreach (get_object_vars($data) as $options) {
            // Only Report dashlets have a reportId.
            if (!$options instanceof stdClass || empty($options->reportId)) {
                continue;
            }

            if (!($options->filtersData ?? null) instanceof stdClass) {
                continue;
            }

            foreach (get_object_vars($options->filtersData) as $name => $filter) {
                if ($filter instanceof stdClass && ($filter->type ?? null) === 'currentYear') {
                    // Null is skipped by the dashlet's SearchManager, so no condition is applied.
                    $options->filtersData->$name = null;
                    $count++;
                }
            }
        }

        if (!$count) {
            return $dashletsOptions;
        }

        return is_array($dashletsOptions) ? Json::decode(Json::encode($data), true) : $data;
    }
}
