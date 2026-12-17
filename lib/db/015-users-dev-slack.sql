-- Schema 15: a user's Slack user in the dev bot's workspace. The dev bot and the live bot share the teams index, so
-- a person's team roles name both Slack users.
ALTER TABLE users ADD COLUMN slack_dev TEXT;
CREATE UNIQUE INDEX users_slack_dev ON users(slack_dev);
