-- =====================================================================
-- Banking Transaction System — Oracle PL/SQL
-- Run in Oracle Live SQL (livesql.oracle.com) or Oracle Database XE.
-- Run the whole script top to bottom. In SQL Developer use "Run Script" (F5).
-- =====================================================================

-- ---------- 0. Clean up (lets you re-run the script) ----------
BEGIN
  FOR t IN (SELECT table_name FROM user_tables
            WHERE table_name IN ('AUDIT_LOG','TRANSACTIONS','ACCOUNTS','CUSTOMERS')) LOOP
    EXECUTE IMMEDIATE 'DROP TABLE ' || t.table_name || ' CASCADE CONSTRAINTS';
  END LOOP;
  FOR s IN (SELECT sequence_name FROM user_sequences
            WHERE sequence_name IN ('CUSTOMER_SEQ','ACCOUNT_SEQ','TXN_SEQ','AUDIT_SEQ')) LOOP
    EXECUTE IMMEDIATE 'DROP SEQUENCE ' || s.sequence_name;
  END LOOP;
END;
/

-- ---------- 1. Tables (normalised schema) ----------
CREATE TABLE customers (
  customer_id  NUMBER        PRIMARY KEY,
  name         VARCHAR2(100) NOT NULL,
  email        VARCHAR2(100) UNIQUE,
  created_at   DATE          DEFAULT SYSDATE
);

CREATE TABLE accounts (
  account_id    NUMBER        PRIMARY KEY,
  customer_id   NUMBER        NOT NULL REFERENCES customers(customer_id),
  account_type  VARCHAR2(10)  NOT NULL CHECK (account_type IN ('SAVINGS','CURRENT')),
  balance       NUMBER(12,2)  DEFAULT 0 NOT NULL CHECK (balance >= 0),
  status        VARCHAR2(10)  DEFAULT 'ACTIVE' NOT NULL CHECK (status IN ('ACTIVE','INACTIVE'))
);

CREATE TABLE transactions (
  txn_id      NUMBER        PRIMARY KEY,
  account_id  NUMBER        NOT NULL REFERENCES accounts(account_id),
  txn_type    VARCHAR2(12)  NOT NULL
              CHECK (txn_type IN ('DEPOSIT','WITHDRAW','TRANSFER_IN','TRANSFER_OUT','INTEREST')),
  amount      NUMBER(12,2)  NOT NULL CHECK (amount > 0),
  txn_date    DATE          DEFAULT SYSDATE NOT NULL
);

CREATE TABLE audit_log (
  audit_id     NUMBER        PRIMARY KEY,
  account_id   NUMBER        NOT NULL,
  old_balance  NUMBER(12,2),
  new_balance  NUMBER(12,2),
  changed_by   VARCHAR2(128),
  changed_on   DATE
);

CREATE INDEX idx_txn_account_date ON transactions(account_id, txn_date);

-- ---------- 2. Sequences (auto IDs) ----------
CREATE SEQUENCE customer_seq START WITH 1;
CREATE SEQUENCE account_seq  START WITH 1001;
CREATE SEQUENCE txn_seq      START WITH 1;
CREATE SEQUENCE audit_seq    START WITH 1;

-- ---------- 3. View (join customers + accounts) ----------
CREATE OR REPLACE VIEW v_account_summary AS
SELECT c.customer_id, c.name, a.account_id, a.account_type, a.balance, a.status
FROM   customers c
JOIN   accounts  a ON a.customer_id = c.customer_id;

-- ---------- 4. Audit trigger ----------
-- Row-level trigger: fires once for every row whose balance changes.
CREATE OR REPLACE TRIGGER trg_account_audit
AFTER UPDATE OF balance ON accounts
FOR EACH ROW
BEGIN
  INSERT INTO audit_log (audit_id, account_id, old_balance, new_balance, changed_by, changed_on)
  VALUES (audit_seq.NEXTVAL, :OLD.account_id, :OLD.balance, :NEW.balance, USER, SYSDATE);
END;
/

-- ---------- 5. Package specification (public interface) ----------
CREATE OR REPLACE PACKAGE bank_pkg AS
  e_insufficient_balance EXCEPTION;
  e_inactive_account     EXCEPTION;

  PROCEDURE deposit (p_account_id NUMBER, p_amount NUMBER);
  PROCEDURE withdraw(p_account_id NUMBER, p_amount NUMBER);
  PROCEDURE transfer(p_from NUMBER, p_to NUMBER, p_amount NUMBER);
  FUNCTION  get_balance(p_account_id NUMBER) RETURN NUMBER;
  PROCEDURE print_statement(p_account_id NUMBER, p_month DATE);
  PROCEDURE post_interest(p_rate_pct NUMBER);
END bank_pkg;
/

-- ---------- 6. Package body (implementation) ----------
CREATE OR REPLACE PACKAGE BODY bank_pkg AS

  -- Private helpers (not in the spec, so callers can't use them directly)
  PROCEDURE check_amount(p_amount NUMBER) IS
  BEGIN
    IF p_amount IS NULL OR p_amount <= 0 THEN
      RAISE_APPLICATION_ERROR(-20003, 'Amount must be greater than zero');
    END IF;
  END check_amount;

  PROCEDURE check_active(p_account_id NUMBER) IS
    v_status accounts.status%TYPE;
  BEGIN
    SELECT status INTO v_status FROM accounts WHERE account_id = p_account_id;  -- NO_DATA_FOUND if missing
    IF v_status <> 'ACTIVE' THEN
      RAISE e_inactive_account;
    END IF;
  END check_active;

  PROCEDURE add_txn(p_account_id NUMBER, p_type VARCHAR2, p_amount NUMBER) IS
  BEGIN
    INSERT INTO transactions (txn_id, account_id, txn_type, amount)
    VALUES (txn_seq.NEXTVAL, p_account_id, p_type, p_amount);
  END add_txn;

  PROCEDURE do_credit(p_account_id NUMBER, p_amount NUMBER, p_type VARCHAR2) IS
  BEGIN
    check_active(p_account_id);
    UPDATE accounts SET balance = balance + p_amount WHERE account_id = p_account_id;
    add_txn(p_account_id, p_type, p_amount);
  END do_credit;

  PROCEDURE do_debit(p_account_id NUMBER, p_amount NUMBER, p_type VARCHAR2) IS
    v_balance accounts.balance%TYPE;
  BEGIN
    check_active(p_account_id);
    -- FOR UPDATE locks the row so two sessions can't withdraw the same money at once
    SELECT balance INTO v_balance FROM accounts WHERE account_id = p_account_id FOR UPDATE;
    IF v_balance < p_amount THEN
      RAISE e_insufficient_balance;
    END IF;
    UPDATE accounts SET balance = balance - p_amount WHERE account_id = p_account_id;
    add_txn(p_account_id, p_type, p_amount);
  END do_debit;

  -- Public procedures
  PROCEDURE deposit(p_account_id NUMBER, p_amount NUMBER) IS
  BEGIN
    check_amount(p_amount);
    do_credit(p_account_id, p_amount, 'DEPOSIT');
    COMMIT;
  EXCEPTION
    WHEN e_inactive_account THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20002, 'Account ' || p_account_id || ' is inactive');
    WHEN NO_DATA_FOUND THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20004, 'Account ' || p_account_id || ' not found');
  END deposit;

  PROCEDURE withdraw(p_account_id NUMBER, p_amount NUMBER) IS
  BEGIN
    check_amount(p_amount);
    do_debit(p_account_id, p_amount, 'WITHDRAW');
    COMMIT;
  EXCEPTION
    WHEN e_insufficient_balance THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20001, 'Insufficient balance in account ' || p_account_id);
    WHEN e_inactive_account THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20002, 'Account ' || p_account_id || ' is inactive');
    WHEN NO_DATA_FOUND THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20004, 'Account ' || p_account_id || ' not found');
  END withdraw;

  -- Debit and credit happen in ONE transaction: both succeed or both are rolled back
  PROCEDURE transfer(p_from NUMBER, p_to NUMBER, p_amount NUMBER) IS
  BEGIN
    check_amount(p_amount);
    IF p_from = p_to THEN
      RAISE_APPLICATION_ERROR(-20005, 'Cannot transfer to the same account');
    END IF;
    do_debit (p_from, p_amount, 'TRANSFER_OUT');
    do_credit(p_to,   p_amount, 'TRANSFER_IN');
    COMMIT;
  EXCEPTION
    WHEN e_insufficient_balance THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20001, 'Insufficient balance in account ' || p_from);
    WHEN e_inactive_account THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20002, 'Transfer failed: an account is inactive');
    WHEN NO_DATA_FOUND THEN
      ROLLBACK;
      RAISE_APPLICATION_ERROR(-20004, 'Transfer failed: account not found');
  END transfer;

  FUNCTION get_balance(p_account_id NUMBER) RETURN NUMBER IS
    v_balance accounts.balance%TYPE;
  BEGIN
    SELECT balance INTO v_balance FROM accounts WHERE account_id = p_account_id;
    RETURN v_balance;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      RAISE_APPLICATION_ERROR(-20004, 'Account ' || p_account_id || ' not found');
  END get_balance;

  -- Explicit cursor + cursor FOR loop
  PROCEDURE print_statement(p_account_id NUMBER, p_month DATE) IS
    CURSOR c_txn IS
      SELECT txn_id, txn_type, amount, txn_date
      FROM   transactions
      WHERE  account_id = p_account_id
      AND    txn_date >= TRUNC(p_month, 'MM')
      AND    txn_date <  ADD_MONTHS(TRUNC(p_month, 'MM'), 1)
      ORDER  BY txn_date, txn_id;
    v_count PLS_INTEGER := 0;
  BEGIN
    DBMS_OUTPUT.PUT_LINE('Statement: account ' || p_account_id || ' - ' || TO_CHAR(p_month, 'Mon YYYY'));
    DBMS_OUTPUT.PUT_LINE(RPAD('TXN', 8) || RPAD('TYPE', 14) || LPAD('AMOUNT', 14) || '  DATE');
    FOR r IN c_txn LOOP
      v_count := v_count + 1;
      DBMS_OUTPUT.PUT_LINE(RPAD(r.txn_id, 8) || RPAD(r.txn_type, 14) ||
                           LPAD(TO_CHAR(r.amount, '9,999,990.00'), 14) || '  ' ||
                           TO_CHAR(r.txn_date, 'DD-MON-YYYY'));
    END LOOP;
    IF v_count = 0 THEN
      DBMS_OUTPUT.PUT_LINE('No transactions this month');
    END IF;
    DBMS_OUTPUT.PUT_LINE('Closing balance: ' || TO_CHAR(get_balance(p_account_id), '9,999,990.00'));
  END print_statement;

  -- Bulk processing: BULK COLLECT loads all rows at once, FORALL sends all DML in one go
  PROCEDURE post_interest(p_rate_pct NUMBER) IS
    TYPE t_ids  IS TABLE OF accounts.account_id%TYPE;
    TYPE t_amts IS TABLE OF accounts.balance%TYPE;
    v_ids  t_ids;
    v_amts t_amts;
  BEGIN
    SELECT account_id, ROUND(balance * p_rate_pct / 100, 2)
    BULK COLLECT INTO v_ids, v_amts
    FROM   accounts
    WHERE  account_type = 'SAVINGS'
    AND    status = 'ACTIVE'
    AND    ROUND(balance * p_rate_pct / 100, 2) > 0;

    FORALL i IN 1 .. v_ids.COUNT
      UPDATE accounts SET balance = balance + v_amts(i) WHERE account_id = v_ids(i);

    FORALL i IN 1 .. v_ids.COUNT
      INSERT INTO transactions (txn_id, account_id, txn_type, amount)
      VALUES (txn_seq.NEXTVAL, v_ids(i), 'INTEREST', v_amts(i));

    COMMIT;
    DBMS_OUTPUT.PUT_LINE(v_ids.COUNT || ' savings account(s) credited with interest');
  EXCEPTION
    WHEN OTHERS THEN
      ROLLBACK;
      RAISE;
  END post_interest;

END bank_pkg;
/

-- ---------- 7. Sample data ----------
INSERT INTO customers (customer_id, name, email) VALUES (customer_seq.NEXTVAL, 'Rahul Patil', 'rahul@example.com');
INSERT INTO customers (customer_id, name, email) VALUES (customer_seq.NEXTVAL, 'Sneha Kulkarni', 'sneha@example.com');

INSERT INTO accounts (account_id, customer_id, account_type, balance) VALUES (account_seq.NEXTVAL, 1, 'SAVINGS', 5000);  -- 1001
INSERT INTO accounts (account_id, customer_id, account_type, balance) VALUES (account_seq.NEXTVAL, 2, 'CURRENT', 2000);  -- 1002
INSERT INTO accounts (account_id, customer_id, account_type, balance, status)
VALUES (account_seq.NEXTVAL, 2, 'SAVINGS', 300, 'INACTIVE');                                                          -- 1003
COMMIT;

-- ---------- 8. Test it ----------
SET SERVEROUTPUT ON;

BEGIN
  bank_pkg.deposit (1001, 1500);
  bank_pkg.withdraw(1002, 500);
  bank_pkg.transfer(1001, 1002, 1000);
  DBMS_OUTPUT.PUT_LINE('Balance 1001: ' || bank_pkg.get_balance(1001));  -- 5500
  DBMS_OUTPUT.PUT_LINE('Balance 1002: ' || bank_pkg.get_balance(1002));  -- 2500
END;
/

-- Error cases: each prints a clear message instead of crashing
BEGIN
  bank_pkg.withdraw(1002, 99999);
EXCEPTION WHEN OTHERS THEN DBMS_OUTPUT.PUT_LINE(SQLERRM);   -- ORA-20001 insufficient balance
END;
/
BEGIN
  bank_pkg.deposit(1003, 100);
EXCEPTION WHEN OTHERS THEN DBMS_OUTPUT.PUT_LINE(SQLERRM);   -- ORA-20002 inactive
END;
/
BEGIN
  bank_pkg.transfer(1001, 9999, 100);
EXCEPTION WHEN OTHERS THEN DBMS_OUTPUT.PUT_LINE(SQLERRM);   -- ORA-20004 not found; debit rolled back
END;
/

BEGIN
  bank_pkg.post_interest(4);                 -- 4% on active savings accounts
  bank_pkg.print_statement(1001, SYSDATE);
END;
/

SELECT * FROM v_account_summary ORDER BY account_id;
SELECT * FROM audit_log ORDER BY audit_id;
