# Banking Transaction System – Oracle PL/SQL

A small core-banking back end written in Oracle SQL and PL/SQL. It handles deposits, withdrawals and fund transfers safely. Every balance change goes through one package, transfers either fully succeed or fully roll back, errors return clear messages, and every change is written to an audit log.

**Tech stack:** Oracle Database (SQL, PL/SQL): package, procedures, function, trigger, explicit cursor, user-defined exceptions, BULK COLLECT / FORALL, sequences, view, index

---

## How to run it

**Option A: Oracle Live SQL (free, nothing to install)**
1. Go to **livesql.oracle.com** and sign in with a free Oracle account.
2. Open a new **SQL Worksheet**, paste the whole of `banking_system_oracle.sql`, and click **Run**.
3. Scroll through the output. You'll see the balances, the three error messages, the interest posting and the monthly statement.

**Option B: Oracle Database XE + SQL Developer**
1. Install Oracle Database XE and Oracle SQL Developer (both free).
2. Open the file and press **F5** (Run Script). Turn on **View → DBMS Output** to see the printed results.

The script starts by dropping its own tables, so you can run it again at any time.

---

## Database design

| Object | Purpose |
|---|---|
| `customers` | Customer details; `email` is UNIQUE |
| `accounts` | One row per account. CHECK constraints: type is `SAVINGS`/`CURRENT`, `balance >= 0`, status is `ACTIVE`/`INACTIVE` |
| `transactions` | Every deposit, withdrawal, transfer and interest posting. CHECK `amount > 0` |
| `audit_log` | Old and new balance for every change, plus who made it and when (filled by the trigger) |
| `customer_seq`, `account_seq`, `txn_seq`, `audit_seq` | Sequences that generate the IDs (accounts start at 1001) |
| `idx_txn_account_date` | Index on `transactions(account_id, txn_date)` that makes statements fast |
| `v_account_summary` | View that joins customers and accounts |

**Why CHECK `balance >= 0` as well as the PL/SQL check?** The package checks the balance first so it can give a friendly message. The constraint is a second safety net: no code path at all can make a balance negative.

---

## How the code works

### Package `bank_pkg`

A **package** groups related code. The **spec** (specification) is the public part, listing what callers can use. The **body** holds the implementation. Helper procedures that are only in the body are **private**, so nobody outside the package can call them. The package is also loaded into memory once per session, which makes later calls faster.

**Public (spec):** `deposit`, `withdraw`, `transfer`, `get_balance`, `print_statement`, `post_interest`, plus two exceptions, `e_insufficient_balance` and `e_inactive_account`.

**Private helpers (body only):**
| Helper | Job |
|---|---|
| `check_amount` | Amount must be greater than 0, otherwise error -20003 |
| `check_active` | Reads the account status. A missing account raises `NO_DATA_FOUND`; an inactive one raises `e_inactive_account` |
| `add_txn` | Inserts a row into `transactions` |
| `do_credit` | Checks the account is active, adds the money and records the transaction |
| `do_debit` | Checks the account is active, **locks the row with `SELECT ... FOR UPDATE`**, checks there's enough balance, subtracts and records |

`deposit`, `withdraw` and `transfer` reuse `do_credit` and `do_debit`, so the rules live in one place.

### Transactions: COMMIT and ROLLBACK

`transfer` calls `do_debit` on the sender and then `do_credit` on the receiver, and **only then** runs `COMMIT`. If anything fails in between (receiver not found, inactive, insufficient balance), the `EXCEPTION` block runs `ROLLBACK`. That undoes the debit too, so money is never lost halfway. The test script checks this by transferring to account 9999, which doesn't exist.

### Row locking: `SELECT ... FOR UPDATE`

Without a lock, two withdrawals running at the same moment could both read a balance of 1,000 and both withdraw 800. `FOR UPDATE` locks the account row, so the second session waits until the first one commits, then reads the new balance.

### Error handling

1. Inside the code, problems raise **named exceptions** (`RAISE e_insufficient_balance;`).
2. Each public procedure catches them, rolls back, and converts them with **`RAISE_APPLICATION_ERROR`** into a clear numbered error for the caller:

| Code | Meaning |
|---|---|
| -20001 | Insufficient balance |
| -20002 | Account inactive |
| -20003 | Amount must be greater than zero |
| -20004 | Account not found (from `NO_DATA_FOUND`) |
| -20005 | Cannot transfer to the same account |

User-defined error numbers must be between -20000 and -20999.

### Audit trigger `trg_account_audit`

`AFTER UPDATE OF balance ON accounts FOR EACH ROW` makes it a **row-level** trigger: it fires once for every row whose balance changes. It uses `:OLD.balance` and `:NEW.balance` to log the before and after values, plus `USER` and `SYSDATE`. Because it's a trigger, the audit happens even if someone updates the table without going through the package.

### Monthly statement: explicit cursor

`print_statement` declares a **cursor** (`CURSOR c_txn IS SELECT ...`) for one account's transactions in one month. It uses `TRUNC(date,'MM')` for the 1st of the month and `ADD_MONTHS(...,1)` for the end. A **cursor FOR loop** (`FOR r IN c_txn LOOP`) opens it, fetches each row and closes it automatically. Output goes through `DBMS_OUTPUT.PUT_LINE`.

### Interest posting: BULK COLLECT and FORALL

`post_interest` credits interest to every active savings account:
- **`BULK COLLECT`** loads all qualifying account IDs and interest amounts into two **collections** (nested tables) in **one** fetch.
- **`FORALL`** sends all the UPDATEs, then all the INSERTs, to the SQL engine in one batch each.

Without them, a loop would switch between the PL/SQL and SQL engines once per row (a "context switch"). For thousands of accounts, bulk processing is much faster.

### `%TYPE`

Variables are declared like `v_balance accounts.balance%TYPE`, so they always match the column's data type. If the column changes from `NUMBER(12,2)` to `NUMBER(14,2)`, the code doesn't need editing.

---

## Test results the script prints

```
Balance 1001: 5500          -- 5000 + 1500 deposit − 1000 transfer
Balance 1002: 2500          -- 2000 − 500 withdrawal + 1000 transfer
ORA-20001: Insufficient balance in account 1002
ORA-20002: Account 1003 is inactive
ORA-20004: Transfer failed: account not found   -- and 1001's debit is rolled back
1 savings account(s) credited with interest      -- 4% of 5500 = 220 → 5720
Statement: account 1001 - ...                    -- deposit, transfer out, interest
```

The two `SELECT`s at the end show the account summary view and every audit-log row.
