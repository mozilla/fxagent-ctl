# Tools a team record may name

`setup.tools` in a team record lists names from this folder. Each `<name>.sh` runs once as root on the
team's runner at boot, before the team's `setup.install` command (which runs as agent).

Rules for a tool script:

- It is reviewed like the rest of this repo. A record holds only its name.
- It skips each step whose result is already there, so a runner from an image that has the tool boots fast.
- It reads a version from the work repo's own files (`$SETUP_REPO`) where the repo pins one.
- It fails with a non-zero exit and one clear line. The boot then writes `/run/fxa-profile/failed`.
- It installs for every user and adds what an agent shell needs to `/etc/agent-env.sh`, once.
