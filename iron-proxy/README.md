# iron-proxy

iron-proxy lets the box call an API without the key entering the box. An [iron-proxy](https://github.com/paradigmxyz/iron-proxy) sidecar holds the key and adds it only to the requests you allow.

> Part of [shellbox](../README.md).

## Usage

```bash
shellbox.sh --iron-proxy                           # default key folder
shellbox.sh --iron-proxy ~/keys/other-api          # another key folder
shellbox.sh --iron-proxy --boxwall proj-a          # inside boxwall
shellbox.sh --iron-proxy -- python3 call_api.py    # run a command in the box
```

The default folder is `~/.config/shellbox/iron-proxy`, or `$XDG_CONFIG_HOME/shellbox/iron-proxy` if that is set. shellbox never creates it. Put a command after `--`, or use `--iron-proxy=DIR`, so the folder and the command cannot be mixed up.

## The key folder

| Path | What |
|---|---|
| `proxy.yaml` | the allowed requests (`allowlist` and `secrets` transforms only) |
| `hosts` | API host names, one per line |
| `secrets/NAME` | one key per file |

The folder and `secrets/` must be mode 0700. Each secret must be mode 0600.

This example lets pi use Venice: the model list, chat and image generation, nothing else.

```bash
D=~/.config/shellbox/iron-proxy
mkdir -p $D/secrets && chmod 700 $D $D/secrets
echo api.venice.ai > $D/hosts
cat > $D/secrets/venice && chmod 600 $D/secrets/venice   # paste key, Enter, Ctrl-D
shellbox.sh --iron-proxy --agent pi
```

`hosts`:

```
api.venice.ai
```

`proxy.yaml`:

```yaml
transforms:
  - name: allowlist
    config:
      rules:
        - host: "api.venice.ai"
          methods: ["GET"]
          paths: ["/api/v1/models"]
        - host: "api.venice.ai"
          methods: ["POST"]
          paths: ["/api/v1/chat/completions"]
        - host: "api.venice.ai"
          methods: ["POST"]
          paths: ["/api/v1/image/generate"]
  - name: secrets
    config:
      secrets:
        - source:
            type: file
            path: /run/iron-proxy/secrets/venice
          inject:
            header: "Authorization"
            formatter: "Bearer {{ .Value }}"
          rules:
            - host: "api.venice.ai"
              methods: ["GET"]
              paths: ["/api/v1/models"]
              require_tls: true
            - host: "api.venice.ai"
              methods: ["POST"]
              paths: ["/api/v1/chat/completions"]
              require_tls: true
            - host: "api.venice.ai"
              methods: ["POST"]
              paths: ["/api/v1/image/generate"]
              require_tls: true
log:
  level: "info"
```

Every secrets rule needs `require_tls: true`, and every host must be listed in `hosts`. shellbox sets the listeners, TLS and DNS. pi's Venice extension needs `VENICE_API_KEY`, so the box gets a fake one and iron-proxy swaps in the real key.

## How it works

Inside the box, the names in `hosts` resolve to the sidecar. The box trusts a per-session CA that can only sign for those names, and the CA key never enters the box. The sidecar adds the key to allowed requests and refuses the rest. With `--boxwall`, the sidecar's own traffic goes through boxwall, so approve the API host there once.

shellbox refuses to start if a key appears in a `-e` value, a forwarded variable or a copied agent config, or if the key folder is mounted into the box. Each request is logged (no headers, bodies or keys) to `~/.local/state/shellbox-iron-proxy/logs/`.

## Limits

The box can use the key for anything the rules allow, as often as it likes. Set a spending cap on the key with the provider. A tool that ignores `/etc/hosts` reaches the API directly, without the key.
