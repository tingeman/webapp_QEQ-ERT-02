# qeq_ert
Web-app for visualizing health data from QEQ-ERT-02 timelapse station


## Setup Instructions

1. Clone the repository:
   ```bash
   git clone https://github.com/yourusername/yourproject.git
   cd yourproject
   ```

2. Create a virtual environment and install dependencies:
   ```bash
   python -m venv venv
   source venv/bin/activate  # On Windows use `venv\Scripts\activate`
   pip install -r requirements.txt
   ```

3. Create environment-specific `.env` files:
   - Create a `.env.development` file for development settings.
   - Create a `.env.production` file for production settings.
   - **Important:** Open the `.env` files and update the configuration values as needed.

4. Set the `FLASK_ENV` environment variable:
   - For development:
     ```bash
     export FLASK_ENV=development
     ```
   - For production:
     ```bash
     export FLASK_ENV=production
     ```

5. Run the application:
   ```bash
   python app.py
   ```

6. Access settings in modules:
   - Use `app.config` to access configuration values.
   - Example:
     ```python
     from your_project import app
     print(app.config['DEBUG'])
     ```



## Deployment (production image)

Deployed on the DTU SUS web server by the infrastructure repository `dtu_sus_web_server`
(`docker/compose_qeqert02.yml`, `ansible/playbook_install_webapp_qeqert02.yml`), behind
nginx at `/app/qeq-ert-02/`. No host port.

- The image: `python:3.13.18-slim` pinned by digest, user `plotly` (uid/gid 30000, no sudo),
  gunicorn on port 8050 (`index:server`, 1 sync worker, no `--reload`), HEALTHCHECK on
  `/app/qeq-ert-02/`. `APP_ENV=production` (also the default) makes `config.py` load
  `app/.env.production`, which is in the image (processing settings, no secrets).
- Served modules: `index.py`, `app.py`, `app1.py`, `app2.py`, `app_debug_page.py`,
  `config.py`. Not used by the image: `db_preparation_thin.py`,
  `extract_temperatures_thin.py`, `voltage_log_processing.py`, `pyabemls/` and
  `update_db.bat` (the processing that writes the data files, run elsewhere), and
  `requirements_old.txt` (an old list, kept for reference).
- `/web_data` (a bind mount of the station's folder on the data share) must hold the four
  files named by `TASK_INFO_FILE`, `BAT_STATS_FILE`, `SUPPLY_DAT_FTR_FILE` and `LS_LOG_FILE`
  in `app/.env.production`. The app reads them once, when gunicorn loads it: without them it
  does not start, and new data shows only after a restart. `GRADIENT_INVERSION_PATH` is only
  checked for inversion images (the page falls back to `no_inversion.png`). The app never
  writes to `/web_data`.
- `compose.yml` and `compose.develop.yml` are for local development (port 8050, data from
  `../00_static_data`); production does not use them.

## Release

Releases are built from a tag by `scripts/build_image.sh` of `dtu_sus_web_server`, in WSL,
from that repository's root:

```bash
bash scripts/build_image.sh webapp_qeqert02 https://github.com/tingeman/webapp_QEQ-ERT-02.git 2026.1
```

It clones the tag, runs a plain `docker build`, then `bash tests/run.sh <image>` in the
checkout, and writes the release bundle only if the tests pass. Tags are CalVer:
`<year>.<n>` (`2026.1`, `2026.2`, ...). The version and the bundle's sha256 then go into
`ansible/vars/releases.yml` of `dtu_sus_web_server`, which deploys the bundle.

### Build and test locally

```bash
docker build -t webapp_qeqert02:local .
bash tests/run.sh webapp_qeqert02:local
```

`tests/run.sh` (see its header) checks the base image pin, the image (user, no sudo,
command, HEALTHCHECK, `.env.production`, `pip check`), that the app does not start with an
empty `/web_data`, and then starts the image with a tiny synthetic `/web_data` (written by
`tests/fixtures/make_web_data.py`, mounted read-only) on a private network: healthy,
`/app/qeq-ert-02/` is 200, the home, Data Acquisitions and debug pages render and their
callbacks answer. No network access, no secrets, no real data; everything is removed
afterwards.

### Dependencies (lock file)

- Direct dependencies: `app/requirements.in`. Lock: `app/requirements.txt`, all transitive
  packages with hashes; the Dockerfile installs it with `pip install --require-hashes`.
- pandas stays below 3: `app_debug_page.py` sets NaN into a boolean Series, which pandas 3
  refuses (the app then does not start); pandas 2.3 only warns.
- The lock holds the versions that ran in production on 2026-12-11 (pip freeze of the
  running container, Python 3.12.11), kept in `app/constraints-production-2025.txt`, so
  the first release behaves as before. Recompile it with
  `python scripts/compile_lock.py --constraints app/constraints-production-2025.txt`;
  the lock must equal that file.
- Upgrading (dash 4, pandas 3, gunicorn 26, ...) is a separate, deliberate release: raise the
  bounds in `requirements.in`, compile with `--upgrade --exclude-newer <date>` (the
  constraints file is not used then), run `tests/run.sh`, check the app, tag a new version.
  Then delete the constraints file or keep it as the record of the old versions. For
  pandas 3, fix `app_debug_page.py` first (see above).
- Compile the lock after editing `requirements.in` (needs Docker and Python 3.8+; uv runs in
  a container of the pinned Python image, versions from `compose.pins.env`):

```bash
python scripts/compile_lock.py                    # keep the locked versions, add/remove what changed
python scripts/compile_lock.py --package dash     # upgrade one package (repeatable)
python scripts/compile_lock.py --upgrade --exclude-newer 2026-11-01   # upgrade all, with a cooldown
```

- Base image: `ARG PYTHON_IMAGE` in the Dockerfile and `QEQ_PYTHON_IMAGE` in
  `compose.pins.env` hold the same `python:<version>-slim@sha256:<digest>` (a test checks
  it). To update, change both (`docker buildx imagetools inspect python:3.13-slim`) and
  recompile the lock.
