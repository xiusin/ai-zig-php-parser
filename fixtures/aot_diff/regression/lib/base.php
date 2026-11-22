<?php
// autoload_static.php 的静态依赖（fixture）：基类 + self/static 常量
namespace Fixture;

class Base
{
    const VERSION = '12.73.0';

    public function selfV()
    {
        return self::VERSION;
    }

    public function staticV()
    {
        return static::VERSION;
    }

    public static function create($class)
    {
        return new $class();
    }
}
