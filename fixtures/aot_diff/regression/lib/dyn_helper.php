<?php
// AOT-CODEGEN-026 回归：动态 require 目标文件（仅函数声明，无顶层副作用）
function dyn_fixture_helper()
{
    return "helper-ok";
}
