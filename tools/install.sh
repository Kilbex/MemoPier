#!/bin/sh
# Install the standalone command only. Agent settings are managed by memopier init.
set -eu
exec sh "$(dirname "$0")/install-standalone.sh" --from-source "$@"
