# Project 06 - Warehouse Robotics: Multi-Warehouse Inventory & Replenishment

Single-file MySQL project: `warehouse_robotics.sql`
Database created by the script: `warehouse_robotics`

## Requirements
- MySQL Server **8.0.16 or later** (needs `SKIP LOCKED`, `CHECK` constraints, window functions)
- MySQL Workbench (any recent version)

## Connect and run (MySQL Workbench)
1. Open Workbench. Under **MySQL Connections** click your local connection
   (or **+** to create one: host `127.0.0.1`, port `3306`, user `root`) and enter the password.
2. **Edit > Preferences > SQL Editor**
   - Set **DBMS connection read timeout** to `600` (the 1M-row step is longer than the default 30 s).
   - Untick **Safe Updates**, then reconnect.
3. **File > Open SQL Script** and choose `warehouse_robotics.sql`.
4. Press **Ctrl+Shift+Enter** (lightning bolt) to run the whole file. Total time is about 35 seconds.
5. Read the result tabs at the bottom.

The script starts with `DROP DATABASE IF EXISTS warehouse_robotics`, so re-running is safe and resets everything.

## What you should see
| Result tab | Meaning |
|---|---|
| Test report | Every row should say **PASS** (21 scenarios) |
| Stock by warehouse / zone | Current on-hand and reserved quantities |
| Pick tasks | Tasks created by the picking wave (split picks and a SHORT task) |
| Load-test count | 1,000,000 ledger rows generated |
| Movement reports | By type, by warehouse, by day (dynamic SQL with bind variables) |
| Stock aging | Age buckets of stock |
| Audit view | Must return **0 rows** (ledger matches balances, reservations match open tasks) |

To skip the 1M-row step, delete the line `CALL movement_loadtest_generate(1000000);`
(or use a smaller multiple of 100000).

## Modules (Oracle package -> MySQL)
| Oracle requirement | MySQL implementation |
|---|---|
| PKG_WAVE_PLANNER | `wave_planner_create_wave`, `wave_planner_claim_task`, `wave_planner_confirm_pick`, `wave_planner_dispatch_order` |
| PKG_BIN_ALLOCATOR | `bin_allocator_allocate` (MEMORY temp table + cursor, split picks, shortage tasks) |
| PKG_REPLENISHMENT | `replenishment_run_rule`, `replenishment_run_rule_safe` (deadlock retry), `replenishment_run_all` |
| PKG_TRANSFER | `transfer_create`, `transfer_dispatch`, `transfer_receive` (loss/damage adjustment) |
| JOB_REPLENISHMENT | `EVENT job_replenishment` (created disabled) |
| Compound triggers | `trg_bal_bi` / `trg_bal_bu` (non-negative stock, reserve limit, bin capacity) |
| Pipelined stock aging | `vw_stock_aging` |
| Dynamic filters + binds | `movement_report` (`PREPARE` / `EXECUTE ... USING`) |
| Inventory movement audit | `vw_inventory_audit` |

## Business rules enforced
- A bin cannot be allocated beyond available quantity.
- Stock movements are append-only (UPDATE and DELETE are blocked).
- A picking task is claimed by exactly one worker.
- Replenishment respects bin capacity and reorder thresholds.
- Transfers move through CREATED -> DISPATCHED -> RECEIVED.

## Manual tests (two Workbench tabs)
**SKIP LOCKED worker queue**
- Tab 1: `CALL wave_planner_claim_task('SLOW-WORKER', NULL, 20, @t); SELECT @t;`
- Tab 2 (within 20 s): `CALL wave_planner_claim_task('FAST-WORKER', NULL, 0, @t); SELECT @t;`
- Tab 2 returns the next task immediately instead of waiting.

**Deadlock analysis** - full step-by-step demo is in PART 12 at the end of the SQL file:
`SHOW ENGINE INNODB STATUS;` then read the *LATEST DETECTED DEADLOCK* section.

**Enable the scheduler**
```sql
SET GLOBAL event_scheduler = ON;
ALTER EVENT job_replenishment ENABLE;
```

## Troubleshooting
| Problem | Fix |
|---|---|
| `Error 1175` safe update mode | Untick Safe Updates in Preferences and reconnect |
| `Lost connection` during the 1M step | Raise the read timeout (step 2) or use a smaller row count |
| `SKIP LOCKED` syntax error | MySQL is older than 8.0.1; upgrade to 8.0.16+ |
| `Error 1418` creating a function | Not expected here; if seen, run `SET GLOBAL log_bin_trust_function_creators = 1;` as an admin |
| `Access denied` on `DROP DATABASE` | Connect with a user that has CREATE / DROP privileges (for example `root`) |
