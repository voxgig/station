<?php

/**
 * A stand-in for an SDK generated without the station feature: the class
 * registers nothing, sits in the global namespace, and keeps its config
 * in a `<Name>Config` class beside it, behind `shared_config()`.
 */

declare(strict_types=1);

class StationTestGenpadSDK
{
    public array $options;

    public function __construct(array $options)
    {
        $this->options = $options;
    }
}

class StationTestGenpadConfig
{
    public static function shared_config(): array
    {
        return ['main' => ['name' => 'StationTestGenpad', 'slug' => 'station-test-genpad',
            'version' => '0.2.0', 'target' => 'php']];
    }
}

class StationTestGenbadSDK extends StationTestGenpadSDK
{
}

class StationTestGenbadConfig
{
    public static function shared_config(): array
    {
        throw new \RuntimeException('no config for you');
    }
}
