# Contributing

Start with the [examples](README.md) and open a small pull request. Explain the host behavior, compatibility impact and tests. Include a regression test for behavior changes. Use synthetic data with no personal information. Follow [the reporting guide](SECURITY.md) for private issues.

## Local checks

Run `python3 tool/verify.py` from the repository root. Add `--offline` for a populated cache. Use stable Dart and Python 3.10 or later. Use a Node release with Web Crypto, such as Node 24, for the JavaScript checks. The Node runner supplies a small test host. It does not exercise a browser or mobile UI.

## Review checklist

* Keep the public API independent of any specific application or reference integration.
* Document each change to stored data or protocol messages. Keep existing fixtures readable or include a versioned migration and rollback plan.
* Explain new dependencies and update lockfiles in the same patch. Check the licenses of redistributed code.
* Include platform and tool versions in your test report. Omit local paths, account identifiers and signing information.
