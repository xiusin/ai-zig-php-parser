<?php
// autoload_static.php 的静态依赖（fixture）：子类常量延迟绑定
// 单独运行本文件时也要能解析基类 ⇒ 形成 main → child → base 的两级静态 require 链
namespace Fixture;

require __DIR__ . '/base.php';

class Child extends Base
{
    const VERSION = '12.73.1';
}
