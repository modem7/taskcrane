# Contributing

## Issues

- Search existing issues before opening a new one.
- Use the provided templates for bug reports and feature requests.

## Pull Requests

- Fork the repo and create your branch from `master`.
- Keep PRs focused — one change per PR.
- Ensure your changes don't break existing functionality.
- Update documentation if needed.

## Running the checks

`bash tests/run-all.sh` runs what CI's lint and test jobs run: shellcheck, pytest, the packaged client check and the shell tests. It takes about 11 minutes, so give it a time limit of 20 minutes or more.

- It needs Linux, shellcheck, Python 3.12 or later with `venv`, and access to PyPI.
- It does not run `tests/e2e.sh`, which installs a worker, or the macOS install job.
- CI runs pytest on Windows, macOS and two Python versions; the script runs it once, with your `python3`.

## Releasing

- Set the version in `pyproject.toml`, `install.sh`, `client/linux_run.py` and `client/.claude-plugin/plugin.json`; a test checks that they agree.
- Change the tags in `README.md` and give the version its section in `CHANGELOG.md`.
- Check `docs/threat-model.md` against the release and change the release it names.
- Push the tag after the merge. The plugin install line in the README works only once the tag exists.

## Code Style

- Follow the `.editorconfig` settings (LF line endings, UTF-8, trailing newline).
- Shell scripts should be POSIX-compatible where possible, or explicitly target bash.
