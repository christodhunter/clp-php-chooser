#!/usr/bin/env bash
# Hostile-input unit tests (helper validators, helper socket, web service, CSRF). Run in the container as root.
exec python3 "$(dirname "${BASH_SOURCE[0]}")/web_unit.py"
