# Unreleased

* `comment` and `haddock` nodes have been split into syntax nodes and a `content` child.
  In queries, the `comment` language is injected into the `content` node.
* Nodes that start with a zero-width layout symbol, like `local_binds` and `context`, now start at their first token
  instead of at the preceding whitespace.
