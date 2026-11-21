<?php
// AOT-CODEGEN-018 回归：容器写「接收者/新建容器」的引用账
//   修复点：
//     1) 属性数组写族（set/push/push_key/set_key2/push_key2）新建的属性数组与子数组
//        在存入容器后归还本地那份引用（原 getPropertyDirect 内部 retain 未还 + 新建未还）；
//     2) array_set/array_set_nested/array_push/property_set 的**接收者**（array/object）
//        与属性数组写族的 obj 实参：若为 getGlobal/load 临时，liveness 判死即归还。
//   断言：宿主对象 unset 后立即析构；其属性容器内的对象随容器释放而析构。
//   失败 exit(1)，由面板按期望退出码 0 捕获。
class A18E {
    public static $log = [];
    public $n;
    public function __construct($n) { $this->n = $n; }
    public function __destruct() { A18E::$log[] = $this->n; }
}
class A18H {
    public static $log = [];
    public $tag;
    public function __construct($t) { $this->tag = $t; }
    public function __destruct() { A18H::$log[] = $this->tag; }
}
class A18P { public $p = null; }
$GLOBALS['a18_fail'] = 0;
function a18_snap_e() { $r = A18E::$log; A18E::$log = []; return $r; }
function a18_snap_h() { $r = A18H::$log; A18H::$log = []; return $r; }
function a18_check($name, $cond) {
    if ($cond) {
        echo "ok " . $name . "\n";
    } else {
        $GLOBALS['a18_fail']++;
        echo "FAIL " . $name . "\n";
    }
}

// 1) 宿主仅有标量属性数组：unset 宿主 ⇒ 宿主即时析构（object 接收者临时引用归还）
$h = new A18H("s1");
$h->arr['k'] = 1;
unset($h);
a18_check("s1.host_dtor", a18_snap_h() === ["s1"] && count(a18_snap_e()) === 0);

// 2) 动态属性单键 set（新建属性数组）
$h = new A18H("s2");
$h->arr['k'] = new A18E("S2");
unset($h);
a18_check("s2.dyn_set_elem", a18_snap_e() === ["S2"] && a18_snap_h() === ["s2"]);

// 3) 动态属性 push（新建属性数组）
$h = new A18H("s3");
$h->arr[] = new A18E("S3");
unset($h);
a18_check("s3.dyn_push_elem", a18_snap_e() === ["S3"] && a18_snap_h() === ["s3"]);

// 4) 动态属性 push_key（新建顶层 + 子数组）
$h = new A18H("s4");
$h->arr['a'][] = new A18E("S4");
unset($h);
a18_check("s4.dyn_push_key_elem", a18_snap_e() === ["S4"] && a18_snap_h() === ["s4"]);

// 5) 动态属性 key2 set（新建顶层 + 两层子数组）
$h = new A18H("s5");
$h->arr['a']['b'] = new A18E("S5");
unset($h);
a18_check("s5.dyn_set_key2_elem", a18_snap_e() === ["S5"] && a18_snap_h() === ["s5"]);

// 6) 已声明数组属性 + key2（顶层不新建，子数组新建）
class A18D { public $arr = []; }
$h = new A18D();
$h->arr['a']['b'] = new A18E("S6");
unset($h);
a18_check("s6.declared_set_key2_elem", a18_snap_e() === ["S6"]);

// 7) 对照：普通数组变量元素 unset
$arr = [];
$arr['k'] = new A18E("S7");
unset($arr);
a18_check("s7.plain_array_elem", a18_snap_e() === ["S7"]);

// 8) 对象属性直接持对象（property_set 的 object 接收者）
$h = new A18P();
$h->p = new A18E("S8");
unset($h);
a18_check("s8.prop_obj_elem", a18_snap_e() === ["S8"]);

echo "A18 DONE\n";
exit($GLOBALS['a18_fail'] === 0 ? 0 : 1);
