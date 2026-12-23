# 内核 ABI 对照记录

`memory_entry_protection.c` 记录内存条目创建和源映射保护行为，包括从代码段映射执行。 `dyldinfo.c` 记录 TASK_DYLD_INFO 布局、镜像可见性、覆盖读取、fork 与 exec 的行为。两个程序及其 XNU 参考记录来自 iDroid。

在 Apple 芯片的 Mac 上，从仓库根目录执行：

```sh
tests/abi/check.sh xnu
tests/abi/check.sh build
```

`xnu` 在 Mac 上编译并运行两项测试，与 `expected/` 中的参考值比较。`build` 在 `build/abi/guest/` 生成已签名的 iOS 客体探针。

设备对照时，把探针放入独立测试根目录的 `/usr/local/bin/`，使用本仓库 ikernel 和专用临时目录运行。将每项测试的标准输出和错误输出完整保存为 `memory_entry_protection.log`、`dyldinfo.log`，放在同一记录目录。执行 `tests/abi/check.sh compare RECORD_DIRECTORY`。缺少结束记录或观测值不一致都会导致比较失败。
