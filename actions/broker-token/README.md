# broker-token

A job using `broker-token` has curl and jq in `/usr/bin` or `/bin`, from apt, as GitHub's Ubuntu
images hold them. The step runs its script with `PATH=/usr/bin:/bin` and none of the job's
environment, so a tool on `GITHUB_PATH` is not reached.

## Narrowing a token to some of its grant's repositories

`repository-ids` names repositories by id, as the broker's policy does, since an id survives a
rename; `gh api repos/<owner>/<name> --jq .id` prints one. A job of a matrix over the grant's
repositories passes its own, such as `repository-ids: ${{ matrix.id }}`, and its token reaches that
repository alone.

The broker refuses an id its grant does not reach (`repository`) and an id given twice (`request`).
A grant over the whole installation narrows to any repository the App is installed on.
