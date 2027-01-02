# Optional TCP 443 listener for the two-host Zen Upgrade installation

This adds a second port on the existing **exit**, forwarding TLS unmodified to its local Zen listener on 8443. Only the configured relay IPv4 and local 127.0.0.1 are accepted by the forwarder. The phone still connects to the relay on TCP 8080, using the existing pinned JSON. The private panel, database, keys, users and limits stay in place. No DNS changes or package downloads are required. No firewall rules are changed.

This is for the unmodified systemd units installed by the two scripts in ../upgrade on Ubuntu. The exit IP must be assigned locally. Check host and provider firewalls. Permit TCP 443 on the exit **only from the relay IPv4**, and permit outbound relay connections to the exit on TCP 443. Preserve existing restrictions on 8443. The relay needs the standard Ubuntu openssl command. This requires actual IP connectivity between hosts.

1. On the **exit**, download zen443.sh from a reviewed revision and run `sudo bash zen443.sh EXIT_IPV4`, replacing EXIT_IPV4 with that host's actual IPv4. PORT_BUSY means leave that listener alone. If successful, diagnostics on stderr include EXIT_443_READY and the public certificate fingerprint. Stdout is a single multi-line shell command.
2. On the **relay**, paste the complete emitted block from sudo through the closing ZEN443. No GitHub access is needed there. It checks the exit certificate before applying a systemd drop-in, restarts only the relay service and repeats the check via port 8080. Existing connections through the relay can drop briefly. A failed second test triggers rollback. NO_ROUTE means no usable TLS certificate arrived, which could be a firewall, transit, service or timeout issue. PIN_MISMATCH means the certificate is unexpected. Never override this check.
3. After IRAN_443_OK, test from the phone with the original profile. To retrieve the first profile on the **exit**, use `sudo bash "$HOME/zen-exit.sh" --profile` if that is where the original installer was saved. Keep the output private. The checks above do not test the phone network or user quota.

For service status use `systemctl status zen443.service` on the exit and `systemctl status zen-http-relay.service` on the relay. The original relay installer refuses any override, including this one. Before using it again, restore the original settings.

## Undo

On the exit, run `bash zen443.sh --undo-command EXIT_IPV4`. Paste its emitted block on the relay and check for IRAN_443_UNDONE. Then run `sudo bash zen443.sh --remove` on the exit. Review any provider firewall rules you added manually. Removing the listener alone does not reset the relay.

## Build and test

Run `python3 port443/build.py` from the repository root to reproduce zen443.sh. The integration workflow uses disposable Ubuntu VMs with local addresses for both hosts. It tests a busy port, certificate mismatch, repeated application, authenticated client traffic, user limits and rollback. It cannot verify an Internet path between two real VPS networks.
