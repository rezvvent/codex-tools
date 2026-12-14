import Domain
import Foundation
import GRDB

enum Migrations {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("01_workspace") { db in
            try db.execute(sql: """
                CREATE TABLE profiles (
                    id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL, payload BLOB NOT NULL
                );
                CREATE TABLE project_bindings (
                    id TEXT PRIMARY KEY NOT NULL, path TEXT NOT NULL UNIQUE,
                    profile_id TEXT REFERENCES profiles(id) ON DELETE SET NULL, payload BLOB NOT NULL
                );
                CREATE TABLE global_context (
                    id TEXT PRIMARY KEY NOT NULL
                );
                INSERT INTO global_context VALUES ('');
                CREATE TABLE profile_targets (
                    target TEXT NOT NULL, context TEXT NOT NULL, project_id TEXT REFERENCES project_bindings(id) ON DELETE CASCADE,
                    profile_id TEXT REFERENCES profiles(id) ON DELETE SET NULL,
                    previous_id TEXT REFERENCES profiles(id) ON DELETE SET NULL,
                    generation INTEGER NOT NULL CHECK (generation >= 0), observed_at REAL, automated INTEGER NOT NULL CHECK (automated IN (0,1)),
                    CHECK (context = COALESCE(project_id, '')), PRIMARY KEY (target, context)
                );
                CREATE TABLE quota_snapshots (
                    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    scope TEXT NOT NULL, captured_at REAL NOT NULL, payload BLOB NOT NULL
                );
                CREATE INDEX quota_scope_time ON quota_snapshots(profile_id, scope, captured_at DESC);
                CREATE TABLE jobs (
                    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    scope TEXT NOT NULL, project_id TEXT NOT NULL REFERENCES project_bindings(id) ON DELETE RESTRICT,
                    thread_id TEXT, turn_id TEXT, phase TEXT NOT NULL, updated_at REAL NOT NULL, payload BLOB NOT NULL
                );
                CREATE INDEX jobs_thread ON jobs(profile_id, scope, thread_id, updated_at DESC);
                CREATE INDEX jobs_project_phase ON jobs(project_id, phase);
                CREATE TABLE switch_events (
                    id TEXT PRIMARY KEY NOT NULL, date REAL NOT NULL, dedupe TEXT UNIQUE, payload BLOB NOT NULL
                );
                CREATE INDEX switch_time ON switch_events(date DESC);
                CREATE TABLE gateway_clients (
                    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE, payload BLOB NOT NULL
                );
                CREATE TABLE usage_samples (
                    id TEXT PRIMARY KEY NOT NULL, date REAL NOT NULL, source TEXT NOT NULL,
                    profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
                    client_id TEXT REFERENCES gateway_clients(id) ON DELETE SET NULL, model TEXT, status INTEGER, payload BLOB NOT NULL
                );
                CREATE INDEX usage_scope_time ON usage_samples(profile_id, source, date DESC);
                CREATE INDEX usage_client_time ON usage_samples(client_id, date DESC);
                CREATE TABLE settings (key TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL);
                """)
        }
        migrator.registerMigration("02_recovery_and_quota") { db in
            try db.execute(sql: """
                DROP TABLE global_context;
                CREATE TABLE operations (
                    name TEXT PRIMARY KEY NOT NULL, idempotency_key TEXT NOT NULL, created_at REAL NOT NULL
                );
                CREATE TABLE counters (
                    key TEXT PRIMARY KEY NOT NULL, input INTEGER NOT NULL, output INTEGER NOT NULL, date REAL NOT NULL
                );
                CREATE TABLE notice_keys (key TEXT PRIMARY KEY NOT NULL, date REAL NOT NULL);
                CREATE INDEX jobs_state_time ON jobs(phase, updated_at DESC);
                """)
        }
        migrator.registerMigration("03_gateway_daily_budgets") { db in
            try db.execute(sql: """
                CREATE TABLE gateway_daily_totals (
                    client_id TEXT NOT NULL REFERENCES gateway_clients(id) ON DELETE CASCADE,
                    day_start REAL NOT NULL, tokens INTEGER NOT NULL CHECK (tokens >= 0),
                    PRIMARY KEY (client_id, day_start)
                );
                """)
            let day = Calendar.current.startOfDay(for: .now)
            let historical = try Store.models(UsageSample.self, db: db, sql: """
                SELECT payload FROM usage_samples WHERE source = 'gateway' AND client_id IS NOT NULL AND date >= ?
                """, arguments: [day.timeIntervalSince1970])
            for value in historical { try Store.countGatewayUsage(value, in: db) }
        }
        migrator.registerMigration("04_task_progress") { db in
            try db.execute(sql: """
                CREATE TABLE task_progress (
                    job_id TEXT PRIMARY KEY NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
                    continued_from TEXT UNIQUE REFERENCES jobs(id) ON DELETE SET NULL,
                    payload BLOB NOT NULL
                );
                """)
        }
        migrator.registerMigration("05_project_backup_profile") { db in
            try db.execute(sql: """
                ALTER TABLE project_bindings ADD COLUMN backup_profile_id TEXT REFERENCES profiles(id) ON DELETE SET NULL
                """)
        }
        return migrator
    }
}
