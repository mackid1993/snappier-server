# Contributing

This repository is only a Docker image of Snappier Server, made for personal use and shared as is, free, with no
expectation of support. It downloads Snappier Server's official releases and runs them; it does not change Snappier
Server in any way. It is not affiliated with Snappy Code, the developer of Snappier IPTV and Snappier Server.

It is not open to issues, questions, feature requests or pull requests.

- **Problems with Snappier Server itself** (recordings, the guide, the dashboard, the app): those belong to Snappier
  Server, not to this image; see [snappierserver.app](https://snappierserver.app). Please don't report problems with
  this container there.
- **Problems with this container** (start-up, the update at start, the GPU, file permissions, reaching the
  server): check the [README](README.md), especially Troubleshooting, and the start-up block at the top of
  `docker logs snappier-server`. The container is provided as is.

You are more than welcome to fork it and make it your own: change whatever you like, remix it, redistribute it,
build on it, under the terms of the [MIT License](LICENSE).
