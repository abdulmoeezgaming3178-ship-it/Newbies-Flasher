# Dynamic Partitions Operation List

`dynamic_partitions_op_list` defines how RapidFlasher resizes or recreates logical partitions inside `super`.

## Directives

- `auto_detect_active_slot` — Automatically appends the active slot suffix (`_a` / `_b`) on A/B devices, or uses unsuffixed names on A-only devices.
- `remove_all_groups` — Unmaps and removes all existing dynamic partitions before rebuilding `super` metadata.
- `add_group <name> <max_size>` — Declares a partition group and its max size in bytes (or `auto`).
- `add <partition> <group>` — Assigns a logical partition to a group.
- `resize <partition> <size>` — Sets the exact size in bytes for a logical partition.

## Recommended Universal Mode (Auto-Detect Incremental Resize)

Works across Qualcomm, MediaTek, Exynos, Tensor, A-only, and Virtual A/B devices without overwriting the device's vendor group name:

```text
auto_detect_active_slot
resize system 3221225472
resize vendor 1073741824
resize product 2147483648
```
