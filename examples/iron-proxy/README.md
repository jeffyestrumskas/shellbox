# iron-proxy

`shellbox.sh --iron-proxy [DIR]` lets the box call an API that needs a key without the key entering the box. shellbox starts an [iron-proxy](https://github.com/paradigmxyz/iron-proxy) sidecar next to the box. Inside the box, the hosts listed in `DIR/hosts` resolve to the sidecar. The sidecar adds the key to the requests that `DIR/proxy.yaml` allows and refuses everything else sent to it. Tools in the box call the API's normal address with no key.

> Part of [shellbox](../../README.md).

## Usage

```bash
shellbox.sh --iron-proxy                           # own Docker network, default folder
shellbox.sh --iron-proxy --boxwall proj-a          # inside boxwall, default folder
shellbox.sh --iron-proxy ~/keys/other-api          # another folder
shellbox.sh --iron-proxy -- python3 call_api.py    # run a command in the box
```

Without `DIR`, shellbox uses `~/.config/shellbox/iron-proxy`, or `$XDG_CONFIG_HOME/shellbox/iron-proxy` when `XDG_CONFIG_HOME` is an absolute path. If that folder does not exist, shellbox stops and says what to put in it; it never creates it.

The word after `--iron-proxy` is taken as `DIR` only if it is an existing folder and does not start with `-`. A word that contains `/` but does not exist is refused, so a mistyped folder never falls back to the default. Anything else is left for the next option or the box's command; put a command after `--` to be sure. `--iron-proxy=DIR` always takes `DIR`.

## The key folder

| Path | What |
|---|---|
| `proxy.yaml` | iron-proxy rules: an `allowlist` and a `secrets` transform only |
| `hosts` | one host name per line |
| `secrets/NAME` | one key per file, the exact bytes with no trailing newline |

[proxy.yaml](proxy.yaml) and [hosts](hosts) in this folder are a template with placeholders. From the repo root:

```bash
mkdir -p ~/.config/shellbox/iron-proxy/secrets && chmod 700 ~/.config/shellbox/iron-proxy ~/.config/shellbox/iron-proxy/secrets
cp examples/iron-proxy/proxy.yaml examples/iron-proxy/hosts ~/.config/shellbox/iron-proxy/   # then edit both
printf '%s' "$(cat)" > ~/.config/shellbox/iron-proxy/secrets/example && chmod 600 ~/.config/shellbox/iron-proxy/secrets/example   # paste the key, Enter, Ctrl-D
```

## pi with Venice

Use [venice-pi.yaml](venice-pi.yaml) as `proxy.yaml`, put `api.venice.ai` in `hosts` and the key in `secrets/venice`, then run `shellbox.sh --iron-proxy --agent pi`. The rules allow the model list, chat and image generation, nothing else.

pi's Venice extension starts only when `VENICE_API_KEY` is set. So when a secrets rule targets `api.venice.ai`, the box gets `VENICE_API_KEY=iron-proxy-injects-the-real-key`, a fake value, and iron-proxy replaces the `Authorization` header pi builds from it with the real key. Your own `VENICE_API_KEY` is then not passed to the box, and `-e VENICE_API_KEY` is refused.

## What shellbox refuses

shellbox refuses to start when:

- `DIR` or `secrets/` is not mode 0700, a secret is not a regular file of mode 0600 owned by you, or a secret contains a line break;
- `DIR` is the work folder or a `-v` source, is inside one or contains one, or is under `~/.shellbox`. These checks apply to the default folder too. Every run, with or without the flag, also refuses to mount the default folder (`~/.config/shellbox/iron-proxy`, and `$XDG_CONFIG_HOME/shellbox/iron-proxy` when set) or `~/.local/state/shellbox-iron-proxy`;
- `proxy.yaml` has anything besides `allowlist` and `secrets` rules, a secret source other than a file in `/run/iron-proxy/secrets/`, a secrets rule without `require_tls: true`, or a host not listed in `hosts`;
- a key's bytes appear in a `-e` value, in a forwarded provider variable, or in the Claude or pi config copied into the box, or a `-e` names a variable after a secret (`secrets/venice` blocks `VENICE` and `VENICE_API_KEY`), or a `-e` sets a variable shellbox fills with a placeholder (see pi with Venice). Those variables are not forwarded to the box either;
- another box already shares the boxwall, or the boxwall already has a sidecar. A sidecar left behind by a killed session is removed at the next start.

## How it works

- **Sidecar.** Built once per pinned release: shellbox downloads the release archive, checks it against the SHA-256 written in `shellbox.sh`, and copies the binary into an empty image. It runs as your user with no capabilities, a read-only file system, a fixed environment, and limits on processes and memory. It gets `proxy.yaml`, `secrets/`, the session CA and the image's public CA bundle, all read-only.
- **Network.** With `--boxwall`, the sidecar shares boxwall's network namespace and listens on `127.0.0.1` only. The box gets boxwall's own hosts file plus the listed names on `127.0.0.1`, mounted read-only. The sidecar's own connections go through boxwall, so approve the API host once in the boxwall window. Without `--boxwall`, shellbox creates a Docker network for this box and the sidecar, and the box resolves the listed names to the sidecar's address. This works with `--runsc` too: the box runs under gVisor and the sidecar under the default runtime.
- **Trust.** For each session shellbox makes a CA with `openssl`: ECDSA P-256, valid for 7 days, and limited by name constraints to the names in `hosts`, so a certificate it signs for any other site fails. The box gets only the certificate, read-only under `/run/shellbox-iron-proxy/`, through `NODE_EXTRA_CA_CERTS` (Node, so Claude Code and pi), and `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE` and `CURL_CA_BUNDLE` (the image's bundle plus the session CA). The CA key never enters the box and is deleted when the box exits.
- **Log.** iron-proxy writes one JSON line per request (host, method, path, result; never headers, bodies or the key) to `~/.local/state/shellbox-iron-proxy/logs/`, mode 0600. The box cannot reach that folder.

## Limits

Whatever the rules allow, the box can spend the key on, as often as it likes. Set a spending cap and any model or scope limits on the key itself, with the API provider. A tool that ignores `/etc/hosts` or connects by IP address goes straight to the API without the key, and the call fails.

## Testing

`SHELLBOX_DRY_RUN=1` prints the docker commands instead of running them. [tests/iron-proxy-dry.sh](../../tests/iron-proxy-dry.sh) uses it to check the commands offline.

[tests/iron-proxy-live.sh](../../tests/iron-proxy-live.sh) runs the live checks on a Docker host with a fake key and prints `passed`, `failed` and `skipped` counts (`--with-boxwall NAME` and `--real` add the boxwall checks and one free call with your key).
