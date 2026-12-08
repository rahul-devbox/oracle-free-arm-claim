# Oracle free ARM server claimer

Keeps asking Oracle Cloud (Mumbai) for the Always Free **VM.Standard.A1.Flex** server
(2 OCPU / 12 GB RAM, Ubuntu 24.04, 100 GB disk) until capacity is free, then stops.

- `claim-a1.sh` — the script. Reuses the `igpt-vcn` network and never creates a second server.
- `.github/workflows/claim.yml` — keeps trying once a minute (each run lasts ~5.5 h; a new run starts every 30 min if none is going). When the server
  exists it opens an issue and disables itself.

## Secrets (Settings → Secrets and variables → Actions)

| Secret | Where to get it |
|---|---|
| `OCI_USER_OCID` | Oracle console → Profile → My profile → API keys → config preview `user=` |
| `OCI_TENANCY_OCID` | same preview, `tenancy=` |
| `OCI_FINGERPRINT` | same preview, `fingerprint=` |
| `OCI_PRIVATE_KEY` | full contents of the downloaded private key `.pem` file |

After the server exists: delete the API key in Oracle and these secrets.
