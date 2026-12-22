# Security

## Reporting a problem

Report a vulnerability privately, through the repository's **Security** tab ("Report a
vulnerability"), not in a public issue. Say what is affected, how to reproduce it, and
which version or commit you tried. You will get an answer within a week, and a fix or a
plan before anything is made public.

## What counts

The engine reads untrusted input from the network and from sync stores, so these are in
scope:

- a feed, a chapters or transcript file, or a directory's answer that makes the engine
  crash, hang, use unbounded memory or disk, run SQL of its choosing, or reach a host it
  shouldn't (the local network, or a scheme other than http and https);
- a sync store, or someone who can write to one, that can change a library beyond the
  fields the model lets it write, or read an encrypted copy without its passphrase;
- a sign-in, passphrase or key that leaves the device, or is kept, other than as
  documented.

Out of scope: what a host app does with the engine, Apple's frameworks themselves, and a
server the reader chose being able to see the sizes and times of an encrypted copy's files,
which is documented.

## Supported versions

Fixes go into the latest release. Before 1.0 there is no other supported line.
