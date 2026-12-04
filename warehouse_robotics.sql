/* =====================================================================
   PROJECT 06 : WAREHOUSE ROBOTICS - MULTI-WAREHOUSE INVENTORY & REPLENISHMENT
   Platform   : MySQL 8.0.16+ (MySQL Workbench)   -  ONE FILE, RUN ONCE
   ---------------------------------------------------------------------
   HOW TO RUN (MySQL Workbench)
     1. Open a connection, File > Open SQL Script > this file.
     2. Edit > Preferences > SQL Editor > "DBMS connection read timeout"
        set to 600  (the 1M-row step needs more than the default 30 s).
        Also UNTICK "Safe Updates" there, then reconnect.
     3. Press the lightning bolt (Ctrl+Shift+Enter) to run the WHOLE file.
     4. Look at the result tabs at the bottom (PART 11 = test report).
   WARNING: line 1 of PART 0 drops and recreates database warehouse_robotics.

   ORACLE PL/SQL  ->  MYSQL EQUIVALENTS USED HERE
     PACKAGE                   -> procedure name prefixes (wave_planner_*, ...)
     Collections (in-memory)   -> TEMPORARY TABLE ... ENGINE=MEMORY + CURSOR
     SKIP LOCKED worker queue  -> SELECT ... FOR UPDATE SKIP LOCKED (8.0+)
     Compound trigger          -> BEFORE INSERT + BEFORE UPDATE trigger pair
     Pipelined function        -> VIEW / result-set procedure (stock aging)
     DBMS_SCHEDULER job        -> EVENT job_replenishment
     Dynamic SQL + binds       -> PREPARE / EXECUTE ... USING
     Deadlock analysis         -> lock ordering + retry + INNODB STATUS (PART 12)
   ===================================================================== */

/* ---------------------------------------------------------------------
   PART 0 : DATABASE
   --------------------------------------------------------------------- */
DROP DATABASE IF EXISTS warehouse_robotics;
CREATE DATABASE warehouse_robotics CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE warehouse_robotics;
SET SQL_SAFE_UPDATES = 0;
SET cte_max_recursion_depth = 1000000;

/* ---------------------------------------------------------------------
   PART 1 : CORE SCHEMA
   --------------------------------------------------------------------- */
CREATE TABLE warehouse (
  warehouse_id   INT AUTO_INCREMENT PRIMARY KEY,
  warehouse_code VARCHAR(10)  NOT NULL UNIQUE,
  name           VARCHAR(80)  NOT NULL,
  city           VARCHAR(60)  NOT NULL
) ENGINE=InnoDB;

CREATE TABLE zone (
  zone_id      INT AUTO_INCREMENT PRIMARY KEY,
  warehouse_id INT NOT NULL,
  zone_code    VARCHAR(10) NOT NULL,
  zone_type    ENUM('RECEIVING','STORAGE','PICK','PACK','DISPATCH') NOT NULL,
  UNIQUE KEY uq_zone (warehouse_id, zone_code),
  CONSTRAINT fk_zone_wh FOREIGN KEY (warehouse_id) REFERENCES warehouse(warehouse_id)
) ENGINE=InnoDB;

CREATE TABLE bin (
  bin_id       INT AUTO_INCREMENT PRIMARY KEY,
  zone_id      INT NOT NULL,
  bin_code     VARCHAR(30) NOT NULL UNIQUE,
  capacity_qty INT NOT NULL CHECK (capacity_qty > 0),
  CONSTRAINT fk_bin_zone FOREIGN KEY (zone_id) REFERENCES zone(zone_id)
) ENGINE=InnoDB;

CREATE TABLE sku (
  sku_id         INT AUTO_INCREMENT PRIMARY KEY,
  sku_code       VARCHAR(30)  NOT NULL UNIQUE,
  description    VARCHAR(120) NOT NULL,
  unit_weight_kg DECIMAL(8,3) NOT NULL DEFAULT 1
) ENGINE=InnoDB;

CREATE TABLE inventory_balance (
  bin_id       INT NOT NULL,
  sku_id       INT NOT NULL,
  on_hand_qty  INT NOT NULL DEFAULT 0,
  reserved_qty INT NOT NULL DEFAULT 0,
  updated_at   TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  PRIMARY KEY (bin_id, sku_id),
  KEY ix_bal_sku (sku_id, bin_id),
  CONSTRAINT fk_bal_bin FOREIGN KEY (bin_id) REFERENCES bin(bin_id),
  CONSTRAINT fk_bal_sku FOREIGN KEY (sku_id) REFERENCES sku(sku_id),
  CONSTRAINT ck_bal_nonneg CHECK (on_hand_qty >= 0 AND reserved_qty >= 0 AND reserved_qty <= on_hand_qty)
) ENGINE=InnoDB;

/* append-only ledger of every physical stock change */
CREATE TABLE stock_movement (
  movement_id   BIGINT AUTO_INCREMENT PRIMARY KEY,
  bin_id        INT NOT NULL,
  sku_id        INT NOT NULL,
  movement_type ENUM('RECEIPT','PICK','REPLENISH_OUT','REPLENISH_IN',
                     'TRANSFER_OUT','TRANSFER_IN','ADJUST','LOSS') NOT NULL,
  qty_change    INT NOT NULL,
  ref_type      VARCHAR(20) NOT NULL,
  ref_id        BIGINT NULL,
  note          VARCHAR(100) NULL,
  created_at    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY ix_mov_bin_sku (bin_id, sku_id, created_at),
  KEY ix_mov_created (created_at),
  KEY ix_mov_sku_type (sku_id, movement_type)
) ENGINE=InnoDB;

CREATE TABLE customer_order (
  order_id     INT AUTO_INCREMENT PRIMARY KEY,
  warehouse_id INT NOT NULL,
  customer     VARCHAR(60) NOT NULL,
  status       ENUM('OPEN','ALLOCATED','SHIPPED') NOT NULL DEFAULT 'OPEN',
  created_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_ord_wh FOREIGN KEY (warehouse_id) REFERENCES warehouse(warehouse_id)
) ENGINE=InnoDB;

CREATE TABLE order_line (
  line_id  INT AUTO_INCREMENT PRIMARY KEY,
  order_id INT NOT NULL,
  sku_id   INT NOT NULL,
  qty      INT NOT NULL CHECK (qty > 0),
  status   ENUM('OPEN','ALLOCATED','PARTIAL','BACKORDER') NOT NULL DEFAULT 'OPEN',
  KEY ix_line_status (status),
  CONSTRAINT fk_line_ord FOREIGN KEY (order_id) REFERENCES customer_order(order_id),
  CONSTRAINT fk_line_sku FOREIGN KEY (sku_id)   REFERENCES sku(sku_id)
) ENGINE=InnoDB;

CREATE TABLE pick_wave (
  wave_id      INT AUTO_INCREMENT PRIMARY KEY,
  warehouse_id INT NOT NULL,
  status       ENUM('OPEN','RELEASED','COMPLETED') NOT NULL DEFAULT 'OPEN',
  created_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_wave_wh FOREIGN KEY (warehouse_id) REFERENCES warehouse(warehouse_id)
) ENGINE=InnoDB;

CREATE TABLE pick_task (
  task_id       BIGINT AUTO_INCREMENT PRIMARY KEY,
  wave_id       INT NOT NULL,
  order_id      INT NOT NULL,
  order_line_id INT NOT NULL,
  sku_id        INT NOT NULL,
  bin_id        INT NULL,                 -- NULL only for SHORT (no stock) tasks
  qty           INT NOT NULL,
  picked_qty    INT NULL,
  status        ENUM('PENDING','CLAIMED','PICKED','SHORT') NOT NULL DEFAULT 'PENDING',
  claimed_by    VARCHAR(40) NULL,
  claimed_at    DATETIME NULL,
  KEY ix_task_queue (status, wave_id, task_id),
  CONSTRAINT fk_task_wave FOREIGN KEY (wave_id)  REFERENCES pick_wave(wave_id),
  CONSTRAINT fk_task_line FOREIGN KEY (order_line_id) REFERENCES order_line(line_id)
) ENGINE=InnoDB;

CREATE TABLE replenishment_rule (
  rule_id       INT AUTO_INCREMENT PRIMARY KEY,
  pick_bin_id   INT NOT NULL,
  sku_id        INT NOT NULL,
  reorder_point INT NOT NULL,
  target_qty    INT NOT NULL,
  enabled       TINYINT NOT NULL DEFAULT 1,
  UNIQUE KEY uq_rule (pick_bin_id, sku_id),
  CONSTRAINT fk_rule_bin FOREIGN KEY (pick_bin_id) REFERENCES bin(bin_id),
  CONSTRAINT fk_rule_sku FOREIGN KEY (sku_id)      REFERENCES sku(sku_id)
) ENGINE=InnoDB;

CREATE TABLE transfer_order (
  transfer_id    INT AUTO_INCREMENT PRIMARY KEY,
  from_bin_id    INT NOT NULL,
  to_bin_id      INT NOT NULL,
  sku_id         INT NOT NULL,
  qty            INT NOT NULL CHECK (qty > 0),
  status         ENUM('CREATED','DISPATCHED','RECEIVED') NOT NULL DEFAULT 'CREATED',
  dispatched_qty INT NULL,
  received_qty   INT NULL,
  loss_qty       INT NOT NULL DEFAULT 0,
  created_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  dispatched_at  DATETIME NULL,
  received_at    DATETIME NULL,
  CONSTRAINT fk_tr_from FOREIGN KEY (from_bin_id) REFERENCES bin(bin_id),
  CONSTRAINT fk_tr_to   FOREIGN KEY (to_bin_id)   REFERENCES bin(bin_id),
  CONSTRAINT fk_tr_sku  FOREIGN KEY (sku_id)      REFERENCES sku(sku_id)
) ENGINE=InnoDB;

CREATE TABLE shipment (
  shipment_id   INT AUTO_INCREMENT PRIMARY KEY,
  order_id      INT NOT NULL UNIQUE,
  status        ENUM('PACKED','DISPATCHED') NOT NULL DEFAULT 'DISPATCHED',
  dispatched_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_ship_ord FOREIGN KEY (order_id) REFERENCES customer_order(order_id)
) ENGINE=InnoDB;

CREATE TABLE test_result (
  test_no   INT AUTO_INCREMENT PRIMARY KEY,
  scenario  VARCHAR(70)  NOT NULL,
  outcome   VARCHAR(6)   NOT NULL,
  detail    VARCHAR(250) NULL
) ENGINE=InnoDB;

CREATE TABLE helper_digits (d TINYINT NOT NULL PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO helper_digits VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9);

/* ---------------------------------------------------------------------
   PART 2 : TRIGGERS  (business rules enforced inside the database)
   --------------------------------------------------------------------- */
DELIMITER $$

/* Rule: stock never negative, reservation never beyond on-hand, bin capacity.
   (Oracle compound trigger -> same logic in BEFORE INSERT and BEFORE UPDATE) */
CREATE TRIGGER trg_bal_bi BEFORE INSERT ON inventory_balance FOR EACH ROW
BEGIN
  DECLARE v_cap INT;
  DECLARE v_other INT;
  IF NEW.on_hand_qty < 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Stock cannot go negative';
  END IF;
  IF NEW.reserved_qty < 0 OR NEW.reserved_qty > NEW.on_hand_qty THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A bin cannot be allocated beyond available quantity';
  END IF;
  SET v_cap   = (SELECT capacity_qty FROM bin WHERE bin_id = NEW.bin_id);
  SET v_other = (SELECT COALESCE(SUM(on_hand_qty),0) FROM inventory_balance
                 WHERE bin_id = NEW.bin_id AND sku_id <> NEW.sku_id);
  IF v_other + NEW.on_hand_qty > v_cap THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Bin capacity exceeded';
  END IF;
END$$

CREATE TRIGGER trg_bal_bu BEFORE UPDATE ON inventory_balance FOR EACH ROW
BEGIN
  DECLARE v_cap INT;
  DECLARE v_other INT;
  IF NEW.on_hand_qty < 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Stock cannot go negative';
  END IF;
  IF NEW.reserved_qty < 0 OR NEW.reserved_qty > NEW.on_hand_qty THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A bin cannot be allocated beyond available quantity';
  END IF;
  IF NEW.on_hand_qty > OLD.on_hand_qty THEN
    SET v_cap   = (SELECT capacity_qty FROM bin WHERE bin_id = NEW.bin_id);
    SET v_other = (SELECT COALESCE(SUM(on_hand_qty),0) FROM inventory_balance
                   WHERE bin_id = NEW.bin_id AND sku_id <> NEW.sku_id);
    IF v_other + NEW.on_hand_qty > v_cap THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Bin capacity exceeded';
    END IF;
  END IF;
END$$

/* Rule: stock movements are append-only */
CREATE TRIGGER trg_mov_bu BEFORE UPDATE ON stock_movement FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'stock_movement is append-only: UPDATE not allowed';
END$$

CREATE TRIGGER trg_mov_bd BEFORE DELETE ON stock_movement FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'stock_movement is append-only: DELETE not allowed';
END$$

/* Rule: a picking task is claimed by exactly one worker */
CREATE TRIGGER trg_task_bu BEFORE UPDATE ON pick_task FOR EACH ROW
BEGIN
  IF OLD.claimed_by IS NOT NULL AND NOT (NEW.claimed_by <=> OLD.claimed_by) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Pick task already claimed by another worker';
  END IF;
END$$

/* Rule: replenishment must respect capacity and thresholds */
CREATE TRIGGER trg_rule_bi BEFORE INSERT ON replenishment_rule FOR EACH ROW
BEGIN
  IF NEW.reorder_point < 0 OR NEW.reorder_point >= NEW.target_qty THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Rule invalid: reorder_point must be >= 0 and < target_qty';
  END IF;
  IF NEW.target_qty > (SELECT capacity_qty FROM bin WHERE bin_id = NEW.pick_bin_id) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Rule invalid: target_qty exceeds bin capacity';
  END IF;
END$$

CREATE TRIGGER trg_rule_bu BEFORE UPDATE ON replenishment_rule FOR EACH ROW
BEGIN
  IF NEW.reorder_point < 0 OR NEW.reorder_point >= NEW.target_qty THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Rule invalid: reorder_point must be >= 0 and < target_qty';
  END IF;
  IF NEW.target_qty > (SELECT capacity_qty FROM bin WHERE bin_id = NEW.pick_bin_id) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Rule invalid: target_qty exceeds bin capacity';
  END IF;
END$$

/* ---------------------------------------------------------------------
   PART 3 : CORE POSTING ROUTINE  (single door for all stock changes)
   Does NOT commit: the caller owns the transaction.
   --------------------------------------------------------------------- */
CREATE PROCEDURE inventory_post_movement(
  IN p_bin_id INT, IN p_sku_id INT, IN p_delta INT, IN p_reserved_delta INT,
  IN p_type VARCHAR(20), IN p_ref_type VARCHAR(20), IN p_ref_id BIGINT, IN p_note VARCHAR(100))
BEGIN
  DECLARE v_exists INT DEFAULT 0;
  SELECT COUNT(*) INTO v_exists FROM inventory_balance
   WHERE bin_id = p_bin_id AND sku_id = p_sku_id FOR UPDATE;
  IF v_exists = 0 THEN
    INSERT INTO inventory_balance (bin_id, sku_id, on_hand_qty, reserved_qty)
    VALUES (p_bin_id, p_sku_id, p_delta, p_reserved_delta);
  ELSE
    UPDATE inventory_balance
       SET on_hand_qty  = on_hand_qty  + p_delta,
           reserved_qty = reserved_qty + p_reserved_delta
     WHERE bin_id = p_bin_id AND sku_id = p_sku_id;
  END IF;
  IF p_delta <> 0 THEN
    INSERT INTO stock_movement (bin_id, sku_id, movement_type, qty_change, ref_type, ref_id, note)
    VALUES (p_bin_id, p_sku_id, p_type, p_delta, p_ref_type, p_ref_id, p_note);
  END IF;
END$$

CREATE PROCEDURE inventory_receive_stock(IN p_bin_id INT, IN p_sku_id INT, IN p_qty INT, IN p_ref VARCHAR(20))
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  IF p_qty IS NULL OR p_qty <= 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Receipt quantity must be positive';
  END IF;
  START TRANSACTION;
  CALL inventory_post_movement(p_bin_id, p_sku_id, p_qty, 0, 'RECEIPT', COALESCE(p_ref,'RECEIPT'), NULL, 'Inbound receipt');
  COMMIT;
END$$

/* ---------------------------------------------------------------------
   PART 4 : BIN ALLOCATOR  (PKG_BIN_ALLOCATOR)
   In-memory availability collection = MEMORY temp table.
   Rows are locked in ascending bin_id order => deadlock-safe ordering.
   Allocation preference: PICK bins first, then STORAGE; splits across bins.
   --------------------------------------------------------------------- */
CREATE PROCEDURE bin_allocator_allocate(
  IN p_wave_id INT, IN p_order_id INT, IN p_line_id INT, IN p_warehouse_id INT,
  IN p_sku_id INT, IN p_qty INT, OUT p_allocated INT)
BEGIN
  DECLARE v_done TINYINT DEFAULT 0;
  DECLARE v_remaining INT;
  DECLARE v_bin INT;
  DECLARE v_avail INT;
  DECLARE v_take INT;
  DECLARE cur CURSOR FOR
    SELECT bin_id, avail_qty FROM tmp_bin_avail ORDER BY pick_rank, avail_qty DESC, bin_id;
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    DROP TEMPORARY TABLE IF EXISTS tmp_bin_avail;
    RESIGNAL;
  END;

  SET p_allocated = 0;
  SET v_remaining = p_qty;
  DROP TEMPORARY TABLE IF EXISTS tmp_bin_avail;
  CREATE TEMPORARY TABLE tmp_bin_avail (
    bin_id INT PRIMARY KEY, avail_qty INT NOT NULL, pick_rank TINYINT NOT NULL
  ) ENGINE=MEMORY;

  START TRANSACTION;
  INSERT INTO tmp_bin_avail (bin_id, avail_qty, pick_rank)
  SELECT ib.bin_id, ib.on_hand_qty - ib.reserved_qty,
         CASE z.zone_type WHEN 'PICK' THEN 0 ELSE 1 END
    FROM inventory_balance ib
    JOIN bin  b ON b.bin_id  = ib.bin_id
    JOIN zone z ON z.zone_id = b.zone_id
   WHERE ib.sku_id = p_sku_id
     AND z.warehouse_id = p_warehouse_id
     AND z.zone_type IN ('PICK','STORAGE')
     AND ib.on_hand_qty - ib.reserved_qty > 0
   ORDER BY ib.bin_id
   FOR UPDATE;

  OPEN cur;
  alloc_loop: LOOP
    FETCH cur INTO v_bin, v_avail;
    IF v_done = 1 OR v_remaining <= 0 THEN LEAVE alloc_loop; END IF;
    SET v_take = LEAST(v_avail, v_remaining);
    UPDATE inventory_balance SET reserved_qty = reserved_qty + v_take
     WHERE bin_id = v_bin AND sku_id = p_sku_id;
    INSERT INTO pick_task (wave_id, order_id, order_line_id, sku_id, bin_id, qty, status)
    VALUES (p_wave_id, p_order_id, p_line_id, p_sku_id, v_bin, v_take, 'PENDING');
    SET v_remaining = v_remaining - v_take;
  END LOOP;
  CLOSE cur;

  IF v_remaining > 0 THEN   -- insufficient stock: record the shortage
    INSERT INTO pick_task (wave_id, order_id, order_line_id, sku_id, bin_id, qty, status)
    VALUES (p_wave_id, p_order_id, p_line_id, p_sku_id, NULL, v_remaining, 'SHORT');
  END IF;
  COMMIT;
  DROP TEMPORARY TABLE IF EXISTS tmp_bin_avail;
  SET p_allocated = p_qty - v_remaining;
END$$

/* ---------------------------------------------------------------------
   PART 5 : WAVE PLANNER  (PKG_WAVE_PLANNER) - bulk wave assignment
   --------------------------------------------------------------------- */
CREATE PROCEDURE wave_planner_create_wave(IN p_warehouse_id INT, OUT p_wave_id INT)
BEGIN
  DECLARE v_done TINYINT DEFAULT 0;
  DECLARE v_line INT;
  DECLARE v_order INT;
  DECLARE v_sku INT;
  DECLARE v_qty INT;
  DECLARE v_alloc INT;
  DECLARE cur CURSOR FOR
    SELECT ol.line_id, ol.order_id, ol.sku_id, ol.qty
      FROM order_line ol JOIN customer_order o ON o.order_id = ol.order_id
     WHERE o.warehouse_id = p_warehouse_id AND o.status = 'OPEN' AND ol.status = 'OPEN'
     ORDER BY ol.line_id;
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

  INSERT INTO pick_wave (warehouse_id, status) VALUES (p_warehouse_id, 'OPEN');
  SET p_wave_id = LAST_INSERT_ID();

  OPEN cur;
  line_loop: LOOP
    FETCH cur INTO v_line, v_order, v_sku, v_qty;
    IF v_done = 1 THEN LEAVE line_loop; END IF;
    CALL bin_allocator_allocate(p_wave_id, v_order, v_line, p_warehouse_id, v_sku, v_qty, v_alloc);
    UPDATE order_line
       SET status = CASE WHEN v_alloc = v_qty THEN 'ALLOCATED'
                         WHEN v_alloc = 0     THEN 'BACKORDER'
                         ELSE 'PARTIAL' END
     WHERE line_id = v_line;
  END LOOP;
  CLOSE cur;

  UPDATE customer_order o SET o.status = 'ALLOCATED'
   WHERE o.warehouse_id = p_warehouse_id AND o.status = 'OPEN'
     AND NOT EXISTS (SELECT 1 FROM order_line ol WHERE ol.order_id = o.order_id AND ol.status = 'OPEN');
  UPDATE pick_wave SET status = 'RELEASED' WHERE wave_id = p_wave_id;
END$$

/* SKIP LOCKED worker queue: concurrent workers never wait on / double-claim a task.
   p_hold_seconds is only for the 2-tab demo (keeps the row lock before commit). */
CREATE PROCEDURE wave_planner_claim_task(
  IN p_worker VARCHAR(40), IN p_wave_id INT, IN p_hold_seconds INT, OUT p_task_id BIGINT)
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  SET p_task_id = NULL;
  START TRANSACTION;
  SELECT task_id INTO p_task_id
    FROM pick_task
   WHERE status = 'PENDING' AND (p_wave_id IS NULL OR wave_id = p_wave_id)
   ORDER BY task_id
   LIMIT 1
   FOR UPDATE SKIP LOCKED;
  IF p_task_id IS NOT NULL THEN
    UPDATE pick_task SET status = 'CLAIMED', claimed_by = p_worker, claimed_at = NOW()
     WHERE task_id = p_task_id;
    IF COALESCE(p_hold_seconds,0) > 0 THEN DO SLEEP(p_hold_seconds); END IF;
  END IF;
  COMMIT;
END$$

CREATE PROCEDURE wave_planner_confirm_pick(IN p_task_id BIGINT, IN p_worker VARCHAR(40), IN p_picked_qty INT)
BEGIN
  DECLARE v_status VARCHAR(10);
  DECLARE v_by VARCHAR(40);
  DECLARE v_bin INT;
  DECLARE v_sku INT;
  DECLARE v_qty INT;
  DECLARE v_pick INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;

  START TRANSACTION;
  SELECT status, claimed_by, bin_id, sku_id, qty
    INTO v_status, v_by, v_bin, v_sku, v_qty
    FROM pick_task WHERE task_id = p_task_id FOR UPDATE;
  IF v_status IS NULL OR v_status <> 'CLAIMED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Task is not in CLAIMED state';
  END IF;
  IF v_by <> p_worker THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Task is claimed by a different worker';
  END IF;
  SET v_pick = COALESCE(p_picked_qty, v_qty);
  IF v_pick < 0 OR v_pick > v_qty THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Picked quantity out of range';
  END IF;
  /* release the whole reservation, remove only what was physically picked */
  CALL inventory_post_movement(v_bin, v_sku, -v_pick, -v_qty, 'PICK', 'PICK_TASK', p_task_id, NULL);
  UPDATE pick_task SET status = 'PICKED', picked_qty = v_pick WHERE task_id = p_task_id;
  COMMIT;
END$$

CREATE PROCEDURE wave_planner_dispatch_order(IN p_order_id INT)
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  START TRANSACTION;
  IF EXISTS (SELECT 1 FROM pick_task WHERE order_id = p_order_id AND status IN ('PENDING','CLAIMED')) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order still has unpicked tasks';
  END IF;
  INSERT INTO shipment (order_id, status) VALUES (p_order_id, 'DISPATCHED');
  UPDATE customer_order SET status = 'SHIPPED' WHERE order_id = p_order_id;
  COMMIT;
END$$

/* ---------------------------------------------------------------------
   PART 6 : REPLENISHMENT  (PKG_REPLENISHMENT + JOB_REPLENISHMENT)
   Locks every balance row of the SKU in the warehouse in bin_id order
   (same order as the allocator) => no lock-order deadlocks.
   --------------------------------------------------------------------- */
CREATE PROCEDURE replenishment_run_rule(IN p_rule_id INT, OUT p_moved INT)
main: BEGIN
  DECLARE v_done TINYINT DEFAULT 0;
  DECLARE v_pick_bin INT;
  DECLARE v_sku INT;
  DECLARE v_reorder INT;
  DECLARE v_target INT;
  DECLARE v_wh INT;
  DECLARE v_cap INT;
  DECLARE v_cur_avail INT;
  DECLARE v_bin_total INT;
  DECLARE v_need INT;
  DECLARE v_take INT;
  DECLARE v_src INT;
  DECLARE v_src_avail INT;
  DECLARE cur CURSOR FOR
    SELECT bin_id, avail_qty FROM tmp_repl_src
     WHERE zone_type = 'STORAGE' AND avail_qty > 0 ORDER BY avail_qty DESC, bin_id;
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    DROP TEMPORARY TABLE IF EXISTS tmp_repl_src;
    RESIGNAL;
  END;

  SET p_moved = 0;
  SELECT r.pick_bin_id, r.sku_id, r.reorder_point, r.target_qty, z.warehouse_id, b.capacity_qty
    INTO v_pick_bin, v_sku, v_reorder, v_target, v_wh, v_cap
    FROM replenishment_rule r
    JOIN bin  b ON b.bin_id  = r.pick_bin_id
    JOIN zone z ON z.zone_id = b.zone_id
   WHERE r.rule_id = p_rule_id AND r.enabled = 1;
  IF v_pick_bin IS NULL THEN LEAVE main; END IF;
  SET v_done = 0;

  DROP TEMPORARY TABLE IF EXISTS tmp_repl_src;
  CREATE TEMPORARY TABLE tmp_repl_src (
    bin_id INT PRIMARY KEY, avail_qty INT NOT NULL, zone_type VARCHAR(10) NOT NULL
  ) ENGINE=MEMORY;

  START TRANSACTION;
  INSERT INTO tmp_repl_src (bin_id, avail_qty, zone_type)
  SELECT ib.bin_id, ib.on_hand_qty - ib.reserved_qty, z.zone_type
    FROM inventory_balance ib
    JOIN bin  b ON b.bin_id  = ib.bin_id
    JOIN zone z ON z.zone_id = b.zone_id
   WHERE ib.sku_id = v_sku AND z.warehouse_id = v_wh
   ORDER BY ib.bin_id
   FOR UPDATE;

  SET v_cur_avail = COALESCE((SELECT on_hand_qty - reserved_qty FROM inventory_balance
                               WHERE bin_id = v_pick_bin AND sku_id = v_sku), 0);
  IF v_cur_avail <= v_reorder THEN
    SET v_bin_total = COALESCE((SELECT SUM(on_hand_qty) FROM inventory_balance WHERE bin_id = v_pick_bin), 0);
    SET v_need = LEAST(v_target - v_cur_avail, v_cap - v_bin_total);   -- never beyond capacity
    IF v_need > 0 THEN
      OPEN cur;
      src_loop: LOOP
        FETCH cur INTO v_src, v_src_avail;
        IF v_done = 1 OR v_need <= 0 THEN LEAVE src_loop; END IF;
        SET v_take = LEAST(v_src_avail, v_need);
        CALL inventory_post_movement(v_src,      v_sku, -v_take, 0, 'REPLENISH_OUT', 'REPLENISH', p_rule_id, NULL);
        CALL inventory_post_movement(v_pick_bin, v_sku,  v_take, 0, 'REPLENISH_IN',  'REPLENISH', p_rule_id, NULL);
        SET v_need  = v_need - v_take;
        SET p_moved = p_moved + v_take;
      END LOOP;
      CLOSE cur;
    END IF;
  END IF;
  COMMIT;
  DROP TEMPORARY TABLE IF EXISTS tmp_repl_src;
END$$

/* wrapper: retries up to 3 times if InnoDB picks us as a deadlock victim (error 1213) */
CREATE PROCEDURE replenishment_run_rule_safe(IN p_rule_id INT, OUT p_moved INT)
BEGIN
  DECLARE v_try INT DEFAULT 0;
  DECLARE v_failed TINYINT DEFAULT 0;
  DECLARE CONTINUE HANDLER FOR 1213 SET v_failed = 1;
  SET p_moved = 0;
  retry_loop: WHILE v_try < 3 DO
    SET v_try = v_try + 1;
    SET v_failed = 0;
    CALL replenishment_run_rule(p_rule_id, p_moved);
    IF v_failed = 0 THEN LEAVE retry_loop; END IF;
  END WHILE;
END$$

CREATE PROCEDURE replenishment_run_all(IN p_warehouse_id INT, OUT p_total_moved INT)
BEGIN
  DECLARE v_done TINYINT DEFAULT 0;
  DECLARE v_rule INT;
  DECLARE v_moved INT;
  DECLARE cur CURSOR FOR
    SELECT r.rule_id FROM replenishment_rule r
      JOIN bin b ON b.bin_id = r.pick_bin_id
      JOIN zone z ON z.zone_id = b.zone_id
     WHERE r.enabled = 1 AND (p_warehouse_id IS NULL OR z.warehouse_id = p_warehouse_id)
     ORDER BY r.rule_id;
  DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
  SET p_total_moved = 0;
  OPEN cur;
  rule_loop: LOOP
    FETCH cur INTO v_rule;
    IF v_done = 1 THEN LEAVE rule_loop; END IF;
    CALL replenishment_run_rule_safe(v_rule, v_moved);
    SET p_total_moved = p_total_moved + COALESCE(v_moved, 0);
  END LOOP;
  CLOSE cur;
END$$

DELIMITER ;

/* Scheduler job (created DISABLED so it never surprises you).
   Enable with:  SET GLOBAL event_scheduler = ON;  ALTER EVENT job_replenishment ENABLE; */
CREATE EVENT job_replenishment
  ON SCHEDULE EVERY 5 MINUTE
  DISABLE
  COMMENT 'Replenishment sweep for all warehouses'
  DO CALL replenishment_run_all(NULL, @job_moved);

DELIMITER $$

/* ---------------------------------------------------------------------
   PART 7 : TRANSFERS  (PKG_TRANSFER)  CREATED -> DISPATCHED -> RECEIVED
   Loss / damage = dispatched_qty - received_qty, recorded in the ledger.
   --------------------------------------------------------------------- */
CREATE PROCEDURE transfer_create(
  IN p_from_bin INT, IN p_to_bin INT, IN p_sku INT, IN p_qty INT, OUT p_transfer_id INT)
BEGIN
  DECLARE v_avail INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  IF p_qty IS NULL OR p_qty <= 0 OR p_from_bin = p_to_bin THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transfer needs qty > 0 and two different bins';
  END IF;
  START TRANSACTION;
  SET v_avail = COALESCE((SELECT on_hand_qty - reserved_qty FROM inventory_balance
                           WHERE bin_id = p_from_bin AND sku_id = p_sku FOR UPDATE), 0);
  IF v_avail < p_qty THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Insufficient available stock for transfer';
  END IF;
  UPDATE inventory_balance SET reserved_qty = reserved_qty + p_qty
   WHERE bin_id = p_from_bin AND sku_id = p_sku;
  INSERT INTO transfer_order (from_bin_id, to_bin_id, sku_id, qty, status)
  VALUES (p_from_bin, p_to_bin, p_sku, p_qty, 'CREATED');
  SET p_transfer_id = LAST_INSERT_ID();
  COMMIT;
END$$

CREATE PROCEDURE transfer_dispatch(IN p_transfer_id INT)
BEGIN
  DECLARE v_status VARCHAR(12);
  DECLARE v_from INT;
  DECLARE v_sku INT;
  DECLARE v_qty INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  START TRANSACTION;
  SET v_status = (SELECT status FROM transfer_order WHERE transfer_id = p_transfer_id FOR UPDATE);
  IF v_status IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transfer not found';
  END IF;
  IF v_status <> 'CREATED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transfer must be CREATED to dispatch';
  END IF;
  SELECT from_bin_id, sku_id, qty INTO v_from, v_sku, v_qty
    FROM transfer_order WHERE transfer_id = p_transfer_id;
  CALL inventory_post_movement(v_from, v_sku, -v_qty, -v_qty, 'TRANSFER_OUT', 'TRANSFER', p_transfer_id, NULL);
  UPDATE transfer_order
     SET status = 'DISPATCHED', dispatched_qty = v_qty, dispatched_at = NOW()
   WHERE transfer_id = p_transfer_id;
  COMMIT;
END$$

CREATE PROCEDURE transfer_receive(IN p_transfer_id INT, IN p_received_qty INT)
BEGIN
  DECLARE v_status VARCHAR(12);
  DECLARE v_to INT;
  DECLARE v_sku INT;
  DECLARE v_disp INT;
  DECLARE v_loss INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
  START TRANSACTION;
  SET v_status = (SELECT status FROM transfer_order WHERE transfer_id = p_transfer_id FOR UPDATE);
  IF v_status IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transfer not found';
  END IF;
  IF v_status <> 'DISPATCHED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transfer must be DISPATCHED to receive';
  END IF;
  SELECT to_bin_id, sku_id, dispatched_qty INTO v_to, v_sku, v_disp
    FROM transfer_order WHERE transfer_id = p_transfer_id;
  IF p_received_qty IS NULL OR p_received_qty < 0 OR p_received_qty > v_disp THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Received quantity must be between 0 and dispatched quantity';
  END IF;
  SET v_loss = v_disp - p_received_qty;
  CALL inventory_post_movement(v_to, v_sku, p_received_qty, 0, 'TRANSFER_IN', 'TRANSFER', p_transfer_id, NULL);
  IF v_loss > 0 THEN   -- zero-qty ledger line documents the in-transit loss/damage
    INSERT INTO stock_movement (bin_id, sku_id, movement_type, qty_change, ref_type, ref_id, note)
    VALUES (v_to, v_sku, 'LOSS', 0, 'TRANSFER', p_transfer_id,
            CONCAT('Transit loss/damage: ', v_loss, ' units'));
  END IF;
  UPDATE transfer_order
     SET status = 'RECEIVED', received_qty = p_received_qty, loss_qty = v_loss, received_at = NOW()
   WHERE transfer_id = p_transfer_id;
  COMMIT;
END$$

/* ---------------------------------------------------------------------
   PART 8 : DYNAMIC MOVEMENT REPORT  (dynamic SQL + bind variables)
   Query text is built dynamically; every VALUE travels as a bind (?).
   Group mode is whitelisted (CASE) so nothing user-typed enters the SQL text.
   --------------------------------------------------------------------- */
CREATE PROCEDURE movement_report(
  IN p_warehouse_id INT, IN p_sku_code VARCHAR(30), IN p_movement_type VARCHAR(20),
  IN p_from DATETIME, IN p_to DATETIME, IN p_group_by VARCHAR(15), IN p_limit INT)
BEGIN
  DECLARE v_select VARCHAR(600);
  DECLARE v_tail   VARCHAR(300);
  DECLARE v_where  VARCHAR(400);

  CASE UPPER(COALESCE(p_group_by,'DETAIL'))
    WHEN 'DETAIL' THEN
      SET v_select = 'm.movement_id, m.created_at, w.warehouse_code, b.bin_code, s.sku_code, m.movement_type, m.qty_change, m.ref_type';
      SET v_tail   = ' ORDER BY m.movement_id DESC';
    WHEN 'BY_TYPE' THEN
      SET v_select = 'm.movement_type, COUNT(*) AS movements, SUM(m.qty_change) AS net_qty, SUM(ABS(m.qty_change)) AS gross_qty';
      SET v_tail   = ' GROUP BY m.movement_type ORDER BY movements DESC';
    WHEN 'BY_SKU' THEN
      SET v_select = 's.sku_code, COUNT(*) AS movements, SUM(m.qty_change) AS net_qty, SUM(ABS(m.qty_change)) AS gross_qty';
      SET v_tail   = ' GROUP BY s.sku_code ORDER BY s.sku_code';
    WHEN 'BY_DAY' THEN
      SET v_select = 'DATE(m.created_at) AS movement_day, COUNT(*) AS movements, SUM(m.qty_change) AS net_qty';
      SET v_tail   = ' GROUP BY DATE(m.created_at) ORDER BY movement_day DESC';
    WHEN 'BY_WAREHOUSE' THEN
      SET v_select = 'w.warehouse_code, COUNT(*) AS movements, SUM(m.qty_change) AS net_qty, SUM(ABS(m.qty_change)) AS gross_qty';
      SET v_tail   = ' GROUP BY w.warehouse_code ORDER BY w.warehouse_code';
    ELSE
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_group_by must be DETAIL, BY_TYPE, BY_SKU, BY_DAY or BY_WAREHOUSE';
  END CASE;

  /* each filter is either a real predicate with a bind, or "? IS NULL" (always true) */
  SET v_where = CONCAT(
    IF(p_warehouse_id   IS NULL, ' AND ? IS NULL', ' AND w.warehouse_id = ?'),
    IF(p_sku_code       IS NULL, ' AND ? IS NULL', ' AND s.sku_code = ?'),
    IF(p_movement_type  IS NULL, ' AND ? IS NULL', ' AND m.movement_type = ?'),
    IF(p_from           IS NULL, ' AND ? IS NULL', ' AND m.created_at >= ?'),
    IF(p_to             IS NULL, ' AND ? IS NULL', ' AND m.created_at <  ?'));

  SET @rpt_wh = p_warehouse_id, @rpt_sku = p_sku_code, @rpt_type = p_movement_type,
      @rpt_from = p_from, @rpt_to = p_to, @rpt_limit = COALESCE(p_limit, 100);
  SET @rpt_sql = CONCAT(
    'SELECT ', v_select,
    ' FROM stock_movement m',
    ' JOIN bin b ON b.bin_id = m.bin_id',
    ' JOIN zone z ON z.zone_id = b.zone_id',
    ' JOIN warehouse w ON w.warehouse_id = z.warehouse_id',
    ' JOIN sku s ON s.sku_id = m.sku_id',
    ' WHERE 1 = 1', v_where, v_tail, ' LIMIT ?');

  PREPARE rpt_stmt FROM @rpt_sql;
  EXECUTE rpt_stmt USING @rpt_wh, @rpt_sku, @rpt_type, @rpt_from, @rpt_to, @rpt_limit;
  DEALLOCATE PREPARE rpt_stmt;
END$$

/* ---------------------------------------------------------------------
   PART 9 : 1,000,000-MOVEMENT LOAD GENERATOR (10 batches x 100,000 rows)
   Rows are tagged ref_type='LOADTEST' so the audit ignores them.
   --------------------------------------------------------------------- */
CREATE PROCEDURE movement_loadtest_generate(IN p_rows INT)
BEGIN
  DECLARE v_batch INT DEFAULT 0;
  DECLARE v_batches INT;
  DECLARE v_pairs INT;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    DROP TEMPORARY TABLE IF EXISTS tmp_pairs;
    RESIGNAL;
  END;
  IF p_rows IS NULL OR p_rows < 100000 OR p_rows > 1000000 OR MOD(p_rows,100000) <> 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'p_rows must be a multiple of 100000 between 100000 and 1000000';
  END IF;
  SET v_batches = p_rows DIV 100000;

  DROP TEMPORARY TABLE IF EXISTS tmp_pairs;
  CREATE TEMPORARY TABLE tmp_pairs (rn INT PRIMARY KEY, bin_id INT NOT NULL, sku_id INT NOT NULL) ENGINE=MEMORY;
  INSERT INTO tmp_pairs (rn, bin_id, sku_id)
  SELECT ROW_NUMBER() OVER (ORDER BY bin_id, sku_id) - 1, bin_id, sku_id FROM inventory_balance;
  SET v_pairs = (SELECT COUNT(*) FROM tmp_pairs);

  WHILE v_batch < v_batches DO
    START TRANSACTION;
    INSERT INTO stock_movement (bin_id, sku_id, movement_type, qty_change, ref_type, ref_id, created_at)
    SELECT p.bin_id, p.sku_id, t.mtype,
           CASE WHEN t.mtype IN ('PICK','REPLENISH_OUT','TRANSFER_OUT') THEN -1 ELSE 1 END * (MOD(t.n,20) + 1),
           'LOADTEST', t.n,
           NOW() - INTERVAL MOD(t.n * 7, 525600) MINUTE
      FROM (SELECT v_batch * 100000 + d1.d + d2.d*10 + d3.d*100 + d4.d*1000 + d5.d*10000 AS n,
                   ELT(MOD(v_batch * 100000 + d1.d + d2.d*10 + d3.d*100 + d4.d*1000 + d5.d*10000, 5) + 1,
                       'RECEIPT','PICK','REPLENISH_IN','REPLENISH_OUT','TRANSFER_OUT') AS mtype
              FROM helper_digits d1, helper_digits d2, helper_digits d3, helper_digits d4, helper_digits d5) t
      JOIN tmp_pairs p ON p.rn = MOD(t.n, v_pairs);
    COMMIT;
    SET v_batch = v_batch + 1;
  END WHILE;
  DROP TEMPORARY TABLE IF EXISTS tmp_pairs;
  SELECT COUNT(*) AS loadtest_rows_in_ledger FROM stock_movement WHERE ref_type = 'LOADTEST';
END$$

DELIMITER ;

/* ---------------------------------------------------------------------
   PART 10 : STOCK AGING (pipelined-style output) + INVENTORY AUDIT VIEWS
   --------------------------------------------------------------------- */
CREATE VIEW vw_stock_aging AS
SELECT w.warehouse_code, z.zone_type, b.bin_code, s.sku_code, ib.on_hand_qty,
       lr.last_inbound_at,
       DATEDIFF(CURDATE(), DATE(lr.last_inbound_at)) AS age_days,
       CASE
         WHEN lr.last_inbound_at IS NULL                              THEN 'UNKNOWN'
         WHEN DATEDIFF(CURDATE(), DATE(lr.last_inbound_at)) <= 30     THEN '0-30'
         WHEN DATEDIFF(CURDATE(), DATE(lr.last_inbound_at)) <= 90     THEN '31-90'
         WHEN DATEDIFF(CURDATE(), DATE(lr.last_inbound_at)) <= 180    THEN '91-180'
         ELSE '180+'
       END AS age_bucket
  FROM inventory_balance ib
  JOIN bin b       ON b.bin_id = ib.bin_id
  JOIN zone z      ON z.zone_id = b.zone_id
  JOIN warehouse w ON w.warehouse_id = z.warehouse_id
  JOIN sku s       ON s.sku_id = ib.sku_id
  LEFT JOIN (SELECT bin_id, sku_id, MAX(created_at) AS last_inbound_at
               FROM stock_movement
              WHERE movement_type IN ('RECEIPT','TRANSFER_IN','REPLENISH_IN')
              GROUP BY bin_id, sku_id) lr
         ON lr.bin_id = ib.bin_id AND lr.sku_id = ib.sku_id
 WHERE ib.on_hand_qty > 0;

/* inventory movement audit: returns ONLY mismatches (an empty result = healthy) */
CREATE VIEW vw_inventory_audit AS
SELECT ib.bin_id, ib.sku_id, ib.on_hand_qty, COALESCE(m.net_qty,0) AS ledger_qty,
       ib.reserved_qty, COALESCE(pt.q,0) + COALESCE(tr.q,0) AS expected_reserved
  FROM inventory_balance ib
  LEFT JOIN (SELECT bin_id, sku_id, SUM(qty_change) AS net_qty
               FROM stock_movement WHERE ref_type <> 'LOADTEST' GROUP BY bin_id, sku_id) m
         ON m.bin_id = ib.bin_id AND m.sku_id = ib.sku_id
  LEFT JOIN (SELECT bin_id, sku_id, SUM(qty) AS q
               FROM pick_task WHERE status IN ('PENDING','CLAIMED') AND bin_id IS NOT NULL
              GROUP BY bin_id, sku_id) pt
         ON pt.bin_id = ib.bin_id AND pt.sku_id = ib.sku_id
  LEFT JOIN (SELECT from_bin_id AS bin_id, sku_id, SUM(qty) AS q
               FROM transfer_order WHERE status = 'CREATED' GROUP BY from_bin_id, sku_id) tr
         ON tr.bin_id = ib.bin_id AND tr.sku_id = ib.sku_id
 WHERE ib.on_hand_qty <> COALESCE(m.net_qty,0)
    OR ib.reserved_qty <> COALESCE(pt.q,0) + COALESCE(tr.q,0);

DELIMITER $$

/* ---------------------------------------------------------------------
   PART 11 : DEMO DATA + AUTOMATED VERIFICATION SCENARIOS
   --------------------------------------------------------------------- */
CREATE PROCEDURE seed_demo_data()
BEGIN
  DECLARE w INT DEFAULT 1;
  DECLARE i INT;
  DECLARE s INT;
  DECLARE v_code VARCHAR(10);
  DECLARE v_zone INT;
  DECLARE v_bin INT;
  DECLARE v_pick_bin INT;

  SET s = 1;
  WHILE s <= 8 DO
    INSERT INTO sku (sku_code, description, unit_weight_kg)
    VALUES (CONCAT('SKU-', LPAD(s,3,'0')), CONCAT('Demo item ', s), 0.5 + s * 0.25);
    SET s = s + 1;
  END WHILE;

  INSERT INTO warehouse (warehouse_code, name, city) VALUES
    ('CHN','Chennai Fulfilment Hub','Chennai'),
    ('BLR','Bangalore Robotics DC','Bangalore'),
    ('HYD','Hyderabad Regional DC','Hyderabad');

  WHILE w <= 3 DO
    SET v_code = (SELECT warehouse_code FROM warehouse WHERE warehouse_id = w);

    INSERT INTO zone (warehouse_id, zone_code, zone_type) VALUES (w, 'RCV', 'RECEIVING');
    SET v_zone = LAST_INSERT_ID();
    INSERT INTO bin (zone_id, bin_code, capacity_qty) VALUES (v_zone, CONCAT(v_code,'-RCV-01'), 5000);

    INSERT INTO zone (warehouse_id, zone_code, zone_type) VALUES (w, 'STO', 'STORAGE');
    SET v_zone = LAST_INSERT_ID();
    SET i = 1;
    WHILE i <= 3 DO
      INSERT INTO bin (zone_id, bin_code, capacity_qty) VALUES (v_zone, CONCAT(v_code,'-S-0',i), 1000);
      SET i = i + 1;
    END WHILE;

    INSERT INTO zone (warehouse_id, zone_code, zone_type) VALUES (w, 'PCK', 'PICK');
    SET v_zone = LAST_INSERT_ID();
    SET i = 1;
    WHILE i <= 2 DO
      INSERT INTO bin (zone_id, bin_code, capacity_qty) VALUES (v_zone, CONCAT(v_code,'-P-0',i), 300);
      SET i = i + 1;
    END WHILE;

    INSERT INTO zone (warehouse_id, zone_code, zone_type) VALUES (w, 'PAK', 'PACK');
    INSERT INTO bin (zone_id, bin_code, capacity_qty) VALUES (LAST_INSERT_ID(), CONCAT(v_code,'-PAK-01'), 500);
    INSERT INTO zone (warehouse_id, zone_code, zone_type) VALUES (w, 'DSP', 'DISPATCH');
    INSERT INTO bin (zone_id, bin_code, capacity_qty) VALUES (LAST_INSERT_ID(), CONCAT(v_code,'-DSP-01'), 500);

    /* opening stock: storage bins S-01, S-02 hold 60 of every SKU */
    SET i = 1;
    WHILE i <= 2 DO
      SET v_bin = (SELECT bin_id FROM bin WHERE bin_code = CONCAT(v_code,'-S-0',i));
      SET s = 1;
      WHILE s <= 8 DO
        CALL inventory_receive_stock(v_bin, s, 60, 'SEED');
        SET s = s + 1;
      END WHILE;
      SET i = i + 1;
    END WHILE;

    /* pick bins hold only 10 per SKU (low) + replenishment rules */
    SET s = 1;
    WHILE s <= 8 DO
      SET v_pick_bin = (SELECT bin_id FROM bin WHERE bin_code = CONCAT(v_code,'-P-0', ((s - 1) MOD 2) + 1));
      CALL inventory_receive_stock(v_pick_bin, s, 10, 'SEED');
      INSERT INTO replenishment_rule (pick_bin_id, sku_id, reorder_point, target_qty)
      VALUES (v_pick_bin, s, 15, 60);
      SET s = s + 1;
    END WHILE;

    SET w = w + 1;
  END WHILE;
END$$

CREATE PROCEDURE run_all_verification()
BEGIN
  DECLARE v_err TINYINT DEFAULT 0;
  DECLARE v_msg VARCHAR(250) DEFAULT '';
  DECLARE v_wave INT;
  DECLARE v_order1 INT;
  DECLARE v_order2 INT;
  DECLARE v_line_split INT;
  DECLARE v_line_short INT;
  DECLARE v_sku1 INT;
  DECLARE v_sku2 INT;
  DECLARE v_sku3 INT;
  DECLARE v_avail2 INT;
  DECLARE v_tasks INT;
  DECLARE v_sum INT;
  DECLARE v_short INT;
  DECLARE v_t1 BIGINT;
  DECLARE v_t2 BIGINT;
  DECLARE v_t3 BIGINT;
  DECLARE v_moved INT;
  DECLARE v_bin1 INT;
  DECLARE v_bin2 INT;
  DECLARE v_before INT;
  DECLARE v_after INT;
  DECLARE v_tr INT;
  DECLARE v_cnt INT;
  DECLARE v_dest_before INT;
  DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
    SET v_err = 1;
  END;

  DELETE FROM test_result;
  SET v_sku1 = (SELECT sku_id FROM sku WHERE sku_code = 'SKU-001');
  SET v_sku2 = (SELECT sku_id FROM sku WHERE sku_code = 'SKU-002');
  SET v_sku3 = (SELECT sku_id FROM sku WHERE sku_code = 'SKU-003');
  SET v_bin1 = (SELECT bin_id FROM bin WHERE bin_code = 'CHN-S-01');
  SET v_bin2 = (SELECT bin_id FROM bin WHERE bin_code = 'BLR-S-01');

  /* T1 : stock cannot go negative */
  SET v_err = 0; SET v_msg = '';
  CALL inventory_post_movement(v_bin1, v_sku3, -999999, 0, 'ADJUST', 'TEST', NULL, 'must fail');
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Non-negative stock (trigger)', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);

  /* T2 : bin cannot be allocated beyond available quantity */
  SET v_err = 0; SET v_msg = '';
  UPDATE inventory_balance SET reserved_qty = on_hand_qty + 1 WHERE bin_id = v_bin1 AND sku_id = v_sku3;
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Cannot reserve beyond available', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);

  /* T3 : stock movements are append-only */
  SET v_err = 0; SET v_msg = '';
  UPDATE stock_movement SET qty_change = 1 WHERE movement_id = 1;
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Append-only ledger: UPDATE blocked', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);
  SET v_err = 0; SET v_msg = '';
  DELETE FROM stock_movement WHERE movement_id = 1;
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Append-only ledger: DELETE blocked', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);

  /* T4 : replenishment rule must respect bin capacity */
  SET v_err = 0; SET v_msg = '';
  INSERT INTO replenishment_rule (pick_bin_id, sku_id, reorder_point, target_qty)
  VALUES (v_bin1, v_sku1, 5, 999999);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Replenishment rule capacity guard', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);

  /* build demand for warehouse 1 (CHN): split pick, insufficient stock, normal lines */
  INSERT INTO customer_order (warehouse_id, customer) VALUES (1, 'Acme Retail');
  SET v_order1 = LAST_INSERT_ID();
  INSERT INTO order_line (order_id, sku_id, qty) VALUES (v_order1, v_sku1, 100);   -- 10 + 60 + 60 available => split
  SET v_line_split = LAST_INSERT_ID();
  INSERT INTO order_line (order_id, sku_id, qty) VALUES (v_order1, v_sku3, 20);
  INSERT INTO customer_order (warehouse_id, customer) VALUES (1, 'Big Bulk Buyer');
  SET v_order2 = LAST_INSERT_ID();
  INSERT INTO order_line (order_id, sku_id, qty) VALUES (v_order2, v_sku2, 500);   -- only 130 exist => short
  SET v_line_short = LAST_INSERT_ID();
  SET v_avail2 = (SELECT COALESCE(SUM(ib.on_hand_qty - ib.reserved_qty),0)
                    FROM inventory_balance ib JOIN bin b ON b.bin_id = ib.bin_id
                    JOIN zone z ON z.zone_id = b.zone_id
                   WHERE ib.sku_id = v_sku2 AND z.warehouse_id = 1 AND z.zone_type IN ('PICK','STORAGE'));

  SET v_err = 0; SET v_msg = '';
  CALL wave_planner_create_wave(1, v_wave);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Bulk wave assignment runs without error', IF(v_err = 0 AND v_wave IS NOT NULL, 'PASS', 'FAIL'),
          CONCAT('wave_id=', COALESCE(v_wave,0), ' ', v_msg));

  /* T5 : split picks across bins */
  SELECT COUNT(*), COALESCE(SUM(qty),0) INTO v_tasks, v_sum
    FROM pick_task WHERE order_line_id = v_line_split AND status = 'PENDING';
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Split picks across bins', IF(v_tasks >= 2 AND v_sum = 100, 'PASS', 'FAIL'),
          CONCAT(v_tasks, ' tasks totalling ', v_sum, ' units'));

  /* T6 : insufficient stock handled (partial allocation + SHORT task) */
  SELECT COALESCE(SUM(CASE WHEN status = 'PENDING' THEN qty END),0),
         COALESCE(SUM(CASE WHEN status = 'SHORT'   THEN qty END),0)
    INTO v_sum, v_short FROM pick_task WHERE order_line_id = v_line_short;
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Insufficient stock => partial + SHORT', IF(v_sum = v_avail2 AND v_short = 500 - v_avail2, 'PASS', 'FAIL'),
          CONCAT('allocated ', v_sum, ', short ', v_short));
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Order line status PARTIAL', IF((SELECT status FROM order_line WHERE line_id = v_line_short) = 'PARTIAL', 'PASS', 'FAIL'), NULL);

  /* T7 : multiple workers claim tasks -> all distinct (SKIP LOCKED queue) */
  CALL wave_planner_claim_task('WORKER-1', v_wave, 0, v_t1);
  CALL wave_planner_claim_task('WORKER-2', v_wave, 0, v_t2);
  CALL wave_planner_claim_task('WORKER-3', v_wave, 0, v_t3);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Multiple workers claim distinct tasks',
          IF(v_t1 IS NOT NULL AND v_t2 IS NOT NULL AND v_t3 IS NOT NULL
             AND v_t1 <> v_t2 AND v_t2 <> v_t3 AND v_t1 <> v_t3, 'PASS', 'FAIL'),
          CONCAT(v_t1, ', ', v_t2, ', ', v_t3));

  /* T8 : a task belongs to exactly one worker */
  SET v_err = 0; SET v_msg = '';
  UPDATE pick_task SET claimed_by = 'WORKER-9' WHERE task_id = v_t1;
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Re-claim by another worker blocked (trigger)', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL wave_planner_confirm_pick(v_t1, 'WORKER-2', NULL);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Wrong worker cannot confirm pick', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);

  /* T9 : correct confirmation updates on-hand and releases reservation */
  SET v_err = 0; SET v_msg = '';
  CALL wave_planner_confirm_pick(v_t1, 'WORKER-1', NULL);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Confirm pick by owner', IF(v_err = 0 AND (SELECT status FROM pick_task WHERE task_id = v_t1) = 'PICKED', 'PASS', 'FAIL'), v_msg);

  /* T10 : replenishment respects thresholds and capacity */
  SET v_before = (SELECT on_hand_qty FROM inventory_balance
                   WHERE bin_id = (SELECT bin_id FROM bin WHERE bin_code = 'CHN-P-02') AND sku_id =
                         (SELECT sku_id FROM sku WHERE sku_code = 'SKU-004'));
  SET v_err = 0; SET v_msg = '';
  CALL replenishment_run_all(1, v_moved);
  SET v_after = (SELECT on_hand_qty FROM inventory_balance
                  WHERE bin_id = (SELECT bin_id FROM bin WHERE bin_code = 'CHN-P-02') AND sku_id =
                        (SELECT sku_id FROM sku WHERE sku_code = 'SKU-004'));
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Replenishment tops up low pick bin', IF(v_err = 0 AND v_moved > 0 AND v_after > v_before, 'PASS', 'FAIL'),
          CONCAT('moved ', v_moved, '; SKU-004 pick bin ', v_before, ' -> ', v_after));
  SET v_cnt = (SELECT COUNT(*) FROM (
                 SELECT b.bin_id FROM inventory_balance ib JOIN bin b ON b.bin_id = ib.bin_id
                  GROUP BY b.bin_id, b.capacity_qty HAVING SUM(ib.on_hand_qty) > b.capacity_qty) x);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('No bin over capacity after replenishment', IF(v_cnt = 0, 'PASS', 'FAIL'), CONCAT(v_cnt, ' bins over capacity'));
  SET v_moved = 0;
  CALL replenishment_run_all(1, v_moved);   -- second sweep: bins already full => nothing to move
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Reorder threshold respected (2nd sweep idle)', IF(v_moved = 0, 'PASS', 'FAIL'), CONCAT('moved ', v_moved));

  /* T11 : transfer CHN -> BLR with transit loss/damage */
  SET v_dest_before = COALESCE((SELECT on_hand_qty FROM inventory_balance WHERE bin_id = v_bin2 AND sku_id = v_sku3), 0);
  SET v_err = 0; SET v_msg = '';
  CALL transfer_create(v_bin1, v_bin2, v_sku3, 40, v_tr);
  CALL transfer_dispatch(v_tr);
  CALL transfer_receive(v_tr, 37);       -- 3 units lost/damaged in transit
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Transfer dispatch/receipt with loss adjustment',
          IF(v_err = 0
             AND (SELECT status FROM transfer_order WHERE transfer_id = v_tr) = 'RECEIVED'
             AND (SELECT loss_qty FROM transfer_order WHERE transfer_id = v_tr) = 3
             AND (SELECT on_hand_qty FROM inventory_balance WHERE bin_id = v_bin2 AND sku_id = v_sku3) = v_dest_before + 37
             AND EXISTS (SELECT 1 FROM stock_movement WHERE movement_type = 'LOSS' AND ref_id = v_tr), 'PASS', 'FAIL'), v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL transfer_receive(v_tr, 37);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Double receipt blocked (state machine)', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);
  SET v_err = 0; SET v_msg = '';
  CALL transfer_create(v_bin1, v_bin2, v_sku3, 999999, v_tr);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Transfer beyond available stock blocked', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);

  /* T12 : inventory movement audit (ledger vs balance, reservations vs open tasks) */
  SET v_cnt = (SELECT COUNT(*) FROM vw_inventory_audit);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Inventory audit: ledger = balance, reserved = open tasks', IF(v_cnt = 0, 'PASS', 'FAIL'), CONCAT(v_cnt, ' mismatches'));

  /* T13 : dynamic report: injection attempt must be rejected (positive runs are in the RUN section) */
  SET v_err = 0; SET v_msg = '';
  CALL movement_report(NULL, NULL, NULL, NULL, NULL, 'DROP TABLE sku', 10);
  INSERT INTO test_result (scenario, outcome, detail)
  VALUES ('Report rejects injected group mode', IF(v_err = 1, 'PASS', 'FAIL'), v_msg);
END$$

DELIMITER ;

/* =====================================================================
   RUN SECTION  (everything below executes automatically)
   ===================================================================== */
CALL seed_demo_data();
CALL run_all_verification();

/* ---- RESULT: test report (all rows should say PASS) ---- */
SELECT test_no, scenario, outcome, detail FROM test_result ORDER BY test_no;

/* ---- RESULT: current stock by warehouse / zone type ---- */
SELECT w.warehouse_code, z.zone_type, COUNT(*) AS bin_sku_rows,
       SUM(ib.on_hand_qty) AS on_hand, SUM(ib.reserved_qty) AS reserved
  FROM inventory_balance ib
  JOIN bin b ON b.bin_id = ib.bin_id JOIN zone z ON z.zone_id = b.zone_id
  JOIN warehouse w ON w.warehouse_id = z.warehouse_id
 GROUP BY w.warehouse_code, z.zone_type ORDER BY w.warehouse_code, z.zone_type;

/* ---- RESULT: pick tasks created by the wave ---- */
SELECT t.task_id, t.wave_id, o.customer, s.sku_code, b.bin_code, t.qty, t.picked_qty, t.status, t.claimed_by
  FROM pick_task t JOIN customer_order o ON o.order_id = t.order_id
  JOIN sku s ON s.sku_id = t.sku_id LEFT JOIN bin b ON b.bin_id = t.bin_id
 ORDER BY t.task_id;

/* ---------------------------------------------------------------------
   PART 11b : 1,000,000-MOVEMENT REPORT TEST
   Takes roughly 30-120 seconds. To skip it, delete the CALL line below,
   or lower the number (multiples of 100000 only, e.g. 200000).
   --------------------------------------------------------------------- */
CALL movement_loadtest_generate(1000000);

/* ---- RESULT: movement reports over 1M rows (dynamic SQL + binds) ---- */
CALL movement_report(NULL, NULL, NULL, NULL, NULL, 'BY_TYPE', 20);
CALL movement_report(NULL, NULL, NULL, NULL, NULL, 'BY_WAREHOUSE', 20);
CALL movement_report(1, 'SKU-001', 'PICK', NOW() - INTERVAL 90 DAY, NOW(), 'BY_DAY', 10);

/* ---- RESULT: stock aging buckets ---- */
SELECT warehouse_code, age_bucket, COUNT(*) AS bin_sku_rows, SUM(on_hand_qty) AS qty
  FROM vw_stock_aging GROUP BY warehouse_code, age_bucket ORDER BY warehouse_code, age_bucket;

/* ---- audit still healthy after 1M load-test rows (must return 0 rows) ---- */
SELECT * FROM vw_inventory_audit;

/* =====================================================================
   PART 12 : DEADLOCK ANALYSIS  (read, then try in two Workbench tabs)
   =====================================================================
   A) HOW THIS PROJECT AVOIDS DEADLOCKS
      * Allocator and replenishment lock inventory_balance rows for a SKU
        in ASCENDING bin_id order (ORDER BY bin_id ... FOR UPDATE).
      * Transfers lock the transfer_order row first, then balances.
      * Worker queue uses SKIP LOCKED => workers never wait on each other.
      * replenishment_run_rule_safe retries up to 3x on error 1213.

   B) SEE A REAL DEADLOCK (two tabs, same connection settings)
      Tab 1:  USE warehouse_robotics; START TRANSACTION;
              UPDATE sku SET description='A' WHERE sku_id=1;
      Tab 2:  USE warehouse_robotics; START TRANSACTION;
              UPDATE sku SET description='B' WHERE sku_id=2;
      Tab 1:  UPDATE sku SET description='A2' WHERE sku_id=2;   -- waits
      Tab 2:  UPDATE sku SET description='B2' WHERE sku_id=1;   -- ERROR 1213 deadlock
      Then in either tab:  SHOW ENGINE INNODB STATUS;  -> section
      "LATEST DETECTED DEADLOCK" shows both transactions, the locks held,
      the locks waited for, and which one was rolled back.
      Run ROLLBACK; in the surviving tab afterwards.
      To log every deadlock to the MySQL error log:
              SET GLOBAL innodb_print_all_deadlocks = ON;

   C) LIVE LOCK-WAIT QUERIES
      SELECT * FROM sys.innodb_lock_waits;
      SELECT * FROM performance_schema.data_locks;

   D) SKIP LOCKED DEMO (two tabs)
      Tab 1:  CALL wave_planner_claim_task('SLOW-WORKER', NULL, 20, @t); SELECT @t;
      Tab 2 (within 20 s):  CALL wave_planner_claim_task('FAST-WORKER', NULL, 0, @t); SELECT @t;
      Tab 2 returns the NEXT task immediately instead of waiting.

   E) TURN ON THE SCHEDULER JOB
      SET GLOBAL event_scheduler = ON;
      ALTER EVENT job_replenishment ENABLE;
   ===================================================================== */
