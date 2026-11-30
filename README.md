# DAppNode package Geth

## Node status report

The package reports Geth's sync phase (header, block and state download, healing, transaction indexing) through its Docker healthcheck, which the dappmanager reads to show the node's status. The healthcheck script is [`geth/node-status.sh`](geth/node-status.sh), installed in the image as `/usr/local/bin/node-status`; it uses the shared helpers from `dappnode/staker-package-scripts`. Its test is [`test/node_status_test.sh`](test/node_status_test.sh): run `sh test/node_status_test.sh` with a clone of `staker-package-scripts` next to this repository, or point `NODE_STATUS_TOOLS` at its `scripts/node_status_tools.sh`.
