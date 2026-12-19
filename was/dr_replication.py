"""Azure Data-in replication checks without a live connection to AWS."""

REPLICATION_USER = "soldining_dr_repl"


def channel_ready(row, host, allow_disconnected=True):
    if not row or not host or row.get("Source_Host") != host:
        return False
    if (row.get("Source_User") != REPLICATION_USER or row.get("Source_Port") != 3306
            or not row.get("Source_UUID") or row.get("Source_SSL_Allowed") != "Yes"
            or row.get("Replica_SQL_Running") != "Yes" or row.get("Last_SQL_Errno") != 0):
        return False
    lag = row.get("Seconds_Behind_Source")
    if row.get("Replica_IO_Running") == "Yes":
        return (row.get("Last_IO_Errno") == 0 and isinstance(lag, int)
                and 0 <= lag <= 5)
    # An AWS outage can disconnect the receiver. Serve the last applied copy only
    # after SQL has consumed all received events. Never tolerate apply/auth errors.
    return (allow_disconnected and row.get("Replica_IO_Running") == "Connecting"
            and row.get("Last_IO_Errno") in (0, 2002, 2003, 2005, 2006, 2013)
            and bool(row.get("Source_Log_File"))
            and row["Source_Log_File"] == row.get("Relay_Source_Log_File")
            and (row.get("Read_Source_Log_Pos") or 0) >= 4
            and row["Read_Source_Log_Pos"] == row.get("Exec_Source_Log_Pos"))


def ready(session, host):
    from sqlalchemy import text
    if tuple(session.execute(text("SELECT @@read_only, @@super_read_only")).one()) != (0, 0):
        return False
    rows = session.execute(text("SHOW REPLICA STATUS")).mappings().all()
    if len(rows) != 1 or not channel_ready(rows[0], host):
        return False
    for table in ("restaurants", "menus", "reservations", "restaurant_requests"):
        session.execute(text(f"SELECT id FROM {table} LIMIT 1")).first()
    return True
