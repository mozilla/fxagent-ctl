-- Schema 14: users, one row for each person (the dashboard's Users page), and user_audit, one row for each change.
-- Team grants stay in the team records; a row here gives the person's Slack user and GitHub login to every team
-- row with the same email, and a disabled user has no role on any team. platform admin stays the TEAM_ADMINS env.
CREATE TABLE users (email TEXT PRIMARY KEY CHECK (email = lower(email)), name TEXT NOT NULL DEFAULT '',
  slack TEXT UNIQUE, github TEXT UNIQUE COLLATE NOCASE, google TEXT,
  status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'disabled')),
  roles TEXT NOT NULL DEFAULT '[]' CHECK (json_valid(roles)), at INTEGER NOT NULL, actor TEXT NOT NULL);
CREATE TABLE user_audit (id INTEGER PRIMARY KEY, at INTEGER NOT NULL, actor TEXT NOT NULL, email TEXT NOT NULL,
  field TEXT NOT NULL, old TEXT, new TEXT);
CREATE INDEX user_audit_email ON user_audit(email, at);
