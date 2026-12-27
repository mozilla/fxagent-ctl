# fxagent

A command line for developers: a sandbox for your team's repo, with your local code in it. This is the first part, the sign-in and the connection. The sandbox commands come next.

## Set it up

You need Node 22 or later. There is nothing to install.

1. Make the command available: `npm link` in this folder, or an alias to `cli/bin/fxagent.js`.
2. Ask your operator for the server's address and the OAuth client. Save them:

   ```bash
   fxagent config set server https://dashboard.example.com
   fxagent config set client_id <client id>
   fxagent config set client_secret    # reads stdin
   ```

3. Sign in with Google: `fxagent login`. On a remote shell, use `fxagent login --no-browser`.

The refresh token is in the macOS Keychain or in libsecret. With neither, it is in a file that only you can read. `fxagent logout` revokes it.

## How the connection works

`fxagent proxy <sandbox>` is an ssh `ProxyCommand`. It opens a WebSocket to the gateway with your Google sign-in, and the gateway relays the bytes to the ssh server of the sandbox. The gateway lets in only the owner of the sandbox. The ssh server then asks for the sandbox's own key.

## Test it

`npm test` runs the CLI against a fake server. `bash lib/cli.check.sh` also runs ssh and a git push through the real gateway code to a local sshd, offline.
