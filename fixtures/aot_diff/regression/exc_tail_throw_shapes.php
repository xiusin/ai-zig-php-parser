<?php
function t_b2() { for ($i = 0; $i < 3; $i++) {} throw new Exception('b2'); }
function t_b3() { $i = 0; while ($i < 3) { $i++; } throw new Exception('b3'); }
function t_b4() { foreach ([1, 2] as $v) {} throw new Exception('b4'); }
function t_b5() { if (true) { $x = 1; } throw new Exception('b5'); }
function t_b6() { for ($i = 0; $i < 3; $i++) { if ($i == 1) continue; } throw new Exception('b6'); }
function t_b7() { $a = []; foreach ([1, 2] as $v) { $a[] = $v; } throw new Exception('b7'); }
function t_b8() { for ($i = 0; $i < 3; $i++) { $s = "x{$i}"; } throw new Exception('b8'); }

foreach (['b2', 'b3', 'b4', 'b5', 'b6', 'b7', 'b8'] as $k) {
    try {
        if ($k === 'b2') t_b2();
        elseif ($k === 'b3') t_b3();
        elseif ($k === 'b4') t_b4();
        elseif ($k === 'b5') t_b5();
        elseif ($k === 'b6') t_b6();
        elseif ($k === 'b7') t_b7();
        else t_b8();
    } catch (Exception $e) {
        echo "caught{$k}:", $e->getMessage(), "\n";
    }
}
echo "after\n";
