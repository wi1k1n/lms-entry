# lms-entry

Sets up my servers from a private repository. On a fresh Ubuntu 24.04 VPS, as root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/wi1k1n/lms-entry/main/install.sh)"
```

It signs in to GitHub with a one-time code, downloads the private repository and starts its setup.
Without access to that repository it does nothing useful, and there are no secrets here.
