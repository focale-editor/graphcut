import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Result of a binary source/sink minimum cut.
@immutable
final class BinaryGraphCutResult {
  /// One byte per input node: one on the source side, zero on the sink side.
  final Uint8List sourceSide;

  /// Capacity of the minimum cut, equal to the maximum flow.
  final double flow;

  /// Number of source-to-sink path augmentations performed.
  final int augmentationCount;

  /// Number of orphaned nodes the search trees had to re-attach or release.
  final int orphanCount;

  /// Time spent computing the maximum flow, excluding final labelling.
  final Duration maxFlowDuration;

  /// Time spent reading the source side of the final cut.
  final Duration reachabilityDuration;

  /// Creates a binary graph-cut result.
  const BinaryGraphCutResult({
    required this.sourceSide,
    required this.flow,
    required this.augmentationCount,
    required this.orphanCount,
    required this.maxFlowDuration,
    required this.reachabilityDuration,
  });
}

/// Solves compact binary graph cuts without allocating one Dart object per edge.
///
/// Input nodes exclude the source and sink, which are implicit. A source-side
/// node has the foreground label; a sink-side node has the background label.
/// Therefore, [setTerminalWeights] connects the source with the background cost
/// and the sink with the foreground cost: the edge cut by assigning a node to
/// one side carries the cost of that assignment.
///
/// The implementation is Boykov and Kolmogorov's search-tree maximum flow, the
/// usual solver for image graph cuts. Unlike Dinic, which rebuilds a complete
/// breadth-first level graph for every phase, it grows one tree from the source
/// and one from the sink and keeps both between augmentations, repairing only
/// the branches an augmentation saturates. Terminal edges are held as one
/// residual per node rather than as arcs. Every traversal is iterative over
/// typed queues, so deep image-grid paths cannot exhaust the Dart call stack.
///
/// When no active node remains, the source tree is exactly the set of nodes
/// reachable from the source in the residual graph: the same minimal source
/// side a breadth-first search after any maximum flow would return.
final class BinaryGraphCut {
  /// Smallest residual capacity treated as usable.
  static const double _residualEpsilon = 1e-5;

  /// Smallest capacity that can influence the residual graph.
  static const double minimumEffectiveCapacity = _residualEpsilon;

  /// Largest symmetric edge whose reverse residual fits in a Float32.
  ///
  /// A saturated edge transfers its full capacity to the reverse arc, which
  /// already held the same amount. This is half of the largest finite Float32,
  /// so twice the capacity still stays finite.
  static const double maximumPairwiseCapacity = 1.7014116317805963e38;

  /// Parent marker of a node attached directly to its terminal.
  static const int _terminal = -2;

  /// Parent marker of a node whose path to its terminal was just broken.
  static const int _orphan = -3;

  /// Parent marker of a node that belongs to neither search tree.
  static const int _free = -1;

  /// Distance standing for an unreachable terminal.
  static const int _infiniteDistance = 0x3FFFFFFF;

  /// Number of input nodes represented by the cut.
  final int nodeCount;

  /// First outgoing residual arc for each input node.
  late final Int32List _head;

  /// Destination node for each residual arc; its pair is at `arc ^ 1`.
  late final Int32List _to;

  /// Next residual arc in the tail node's adjacency list.
  late final Int32List _next;

  /// Remaining capacity for each residual arc.
  late final Float32List _capacity;

  /// Source residual minus sink residual for each node.
  late final Float64List _terminalResidual;

  /// Whether each input node already received its terminal weights.
  late final Uint8List _terminalSet;

  /// Flow already sent straight through each node's two terminal edges.
  double _terminalFlow = 0;

  /// Number of residual arcs written into the fixed-capacity arrays.
  int _arcCount = 0;

  /// Number of nodes whose terminal weights have been supplied.
  int _terminalCount = 0;

  /// Whether [solve] has consumed the residual capacities.
  bool _solved = false;

  /// Creates a solver sized for all pairwise edges.
  ///
  /// [pairwiseEdgeCount] is the number of undirected node pairs. Sizing is
  /// exact: every logical edge needs two residual arcs, and terminal edges are
  /// stored per node.
  BinaryGraphCut({required this.nodeCount, required int pairwiseEdgeCount}) {
    if (nodeCount <= 0 || nodeCount >= _infiniteDistance) {
      throw ArgumentError.value(nodeCount, 'nodeCount', 'must fit the search-tree distance range');
    }
    if (pairwiseEdgeCount < 0 || pairwiseEdgeCount > 0x40000000) {
      throw ArgumentError.value(pairwiseEdgeCount, 'pairwiseEdgeCount', 'must fit signed 32-bit arc indices');
    }
    final int maximumArcCount = pairwiseEdgeCount * 2;
    _head = Int32List(nodeCount)..fillRange(0, nodeCount, -1);
    _to = Int32List(maximumArcCount);
    _next = Int32List(maximumArcCount);
    _capacity = Float32List(maximumArcCount);
    _terminalResidual = Float64List(nodeCount);
    _terminalSet = Uint8List(nodeCount);
  }

  /// Number of pairwise residual arcs in the fully constructed graph.
  int get residualArcCount => _arcCount;

  /// Approximate bytes occupied by the graph's typed storage.
  int get approximateStorageBytes => _head.lengthInBytes + _to.lengthInBytes + _next.lengthInBytes + _capacity.lengthInBytes + _terminalResidual.lengthInBytes + _terminalSet.lengthInBytes;

  /// Adds the foreground and background costs for [node].
  ///
  /// With source meaning foreground, assigning the node to background cuts
  /// `source → node`, so that edge receives [backgroundCost]. Assigning it to
  /// foreground cuts `node → sink`, which receives [foregroundCost].
  void setTerminalWeights(
    int node, {
    required double foregroundCost,
    required double backgroundCost,
  }) {
    _checkMutable();
    _checkNode(node);
    if (_terminalSet[node] != 0) {
      throw StateError('Terminal weights were already set for node $node.');
    }
    _checkCapacity(foregroundCost, 'foregroundCost');
    _checkCapacity(backgroundCost, 'backgroundCost');
    // Whatever both terminal edges can carry flows straight through the node;
    // only the difference remains for the search trees.
    _terminalFlow += math.min(foregroundCost, backgroundCost);
    _terminalResidual[node] = backgroundCost - foregroundCost;
    _terminalSet[node] = 1;
    _terminalCount++;
  }

  /// Adds a symmetric penalty for assigning [first] and [second] differently.
  void addPairwiseEdge(int first, int second, double capacity) {
    _checkMutable();
    _checkNode(first);
    _checkNode(second);
    if (first == second) {
      throw ArgumentError('A pairwise edge must connect two different nodes.');
    }
    _checkCapacity(capacity, 'capacity');
    if (capacity > maximumPairwiseCapacity) {
      throw ArgumentError.value(capacity, 'capacity', 'reverse residual exceeds Float32 range');
    }
    if (_arcCount + 2 > _capacity.length) {
      throw StateError('More graph edges were added than declared.');
    }
    _to[_arcCount] = second;
    _capacity[_arcCount] = capacity;
    _next[_arcCount] = _head[first];
    _head[first] = _arcCount++;
    _to[_arcCount] = first;
    _capacity[_arcCount] = capacity;
    _next[_arcCount] = _head[second];
    _head[second] = _arcCount++;
  }

  /// Computes the maximum flow and returns the corresponding minimum cut.
  BinaryGraphCutResult solve() {
    _checkMutable();
    if (_terminalCount != nodeCount) {
      throw StateError('Terminal weights must be set exactly once for every node.');
    }
    if (_arcCount != _capacity.length) {
      throw StateError('The declared pairwise edge count does not match the added edges.');
    }
    _solved = true;
    final Stopwatch maxFlowStopwatch = Stopwatch()..start();
    final _SearchTrees trees = _SearchTrees(this)..run();
    maxFlowStopwatch.stop();
    final Stopwatch reachabilityStopwatch = Stopwatch()..start();
    final Uint8List sourceSide = Uint8List(nodeCount);
    for (int node = 0; node < nodeCount; node++) {
      if (trees.parent[node] != _free && trees.inSinkTree[node] == 0) {
        sourceSide[node] = 1;
      }
    }
    reachabilityStopwatch.stop();
    return BinaryGraphCutResult(
      sourceSide: sourceSide,
      flow: _terminalFlow + trees.flow,
      augmentationCount: trees.augmentations,
      orphanCount: trees.orphans,
      maxFlowDuration: maxFlowStopwatch.elapsed,
      reachabilityDuration: reachabilityStopwatch.elapsed,
    );
  }

  /// Rejects graph mutation after the residual network has been consumed.
  void _checkMutable() {
    if (_solved) {
      throw StateError('A graph cut solver cannot be reused after solve().');
    }
  }

  /// Validates one input-node index.
  void _checkNode(int node) {
    if (node < 0 || node >= nodeCount) {
      throw RangeError.range(node, 0, nodeCount - 1, 'node');
    }
  }

  /// Validates one finite non-negative edge capacity.
  void _checkCapacity(double capacity, String name) {
    if (!capacity.isFinite || capacity < 0) {
      throw ArgumentError.value(capacity, name, 'must be finite and non-negative');
    }
  }
}

/// The two search trees of one Boykov–Kolmogorov maximum-flow run.
///
/// A node's parent is the arc leading from it to its parent, or a marker for a
/// terminal, orphan or free node. In the source tree flow runs parent → child,
/// along the pair of that arc; in the sink tree it runs child → parent. Timestamps
/// and distances cache, per augmentation, how far a node is from its terminal,
/// which keeps orphan adoption close to the shortest valid attachment.
final class _SearchTrees {
  /// Graph whose residual capacities are consumed.
  final BinaryGraphCut graph;

  /// Parent arc of each node, or one of the tree markers.
  final Int32List parent;

  /// Whether each attached node belongs to the sink tree.
  final Uint8List inSinkTree;

  /// Growth step at which [distance] was last confirmed.
  ///
  /// Stored as doubles, which hold every integer below 2^53 exactly on all
  /// platforms, so the counter never wraps on long runs. Their order matters.
  final Float64List timestamp;

  /// Confirmed distance to the node's terminal.
  final Int32List distance;

  /// Whether each node is waiting in, or being processed from, the active queue.
  final Uint8List queued;

  /// Ring of active nodes, whose unexplored neighbours can extend a tree.
  final Int32List _active;

  /// Ring of orphans awaiting a new parent.
  final Int32List _orphanQueue;

  /// Next active node to process in [_active].
  int _activeRead = 0;

  /// Next insertion position in [_active].
  int _activeWrite = 0;

  /// Next orphan to process in [_orphanQueue].
  int _orphanRead = 0;

  /// Next insertion position in [_orphanQueue].
  int _orphanWrite = 0;

  /// Current growth step stamp.
  double _time = 0;

  /// Flow pushed through non-terminal paths.
  double flow = 0;

  /// Number of augmenting paths.
  int augmentations = 0;

  /// Number of orphans processed.
  int orphans = 0;

  /// Creates the working state for [graph].
  _SearchTrees(this.graph)
    : parent = Int32List(graph.nodeCount),
      inSinkTree = Uint8List(graph.nodeCount),
      timestamp = Float64List(graph.nodeCount),
      distance = Int32List(graph.nodeCount),
      queued = Uint8List(graph.nodeCount),
      _active = Int32List(graph.nodeCount + 1),
      _orphanQueue = Int32List(graph.nodeCount + 1);

  /// Runs the growth, augmentation and adoption stages until no path remains.
  void run() {
    final Float64List residual = graph._terminalResidual;
    const double epsilon = BinaryGraphCut._residualEpsilon;
    for (int node = 0; node < graph.nodeCount; node++) {
      final double value = residual[node];
      if (value > epsilon || value < -epsilon) {
        parent[node] = BinaryGraphCut._terminal;
        inSinkTree[node] = value < 0 ? 1 : 0;
        distance[node] = 1;
        _activate(node);
      } else {
        parent[node] = BinaryGraphCut._free;
      }
    }

    final Int32List head = graph._head;
    final Int32List to = graph._to;
    final Int32List next = graph._next;
    final Float32List capacity = graph._capacity;
    int current = -1;
    while (true) {
      int node = current;
      if (node != -1) {
        queued[node] = 0;
        if (parent[node] == BinaryGraphCut._free) {
          node = -1;
        }
      }
      if (node == -1) {
        node = _nextActive();
        if (node == -1) {
          break;
        }
      }

      // Growth: extend this node's tree until it touches the other one.
      int bridge = -1;
      if (inSinkTree[node] == 0) {
        for (int arc = head[node]; arc != -1; arc = next[arc]) {
          if (capacity[arc] <= epsilon) {
            continue;
          }
          final int neighbour = to[arc];
          final int neighbourParent = parent[neighbour];
          if (neighbourParent == BinaryGraphCut._free) {
            inSinkTree[neighbour] = 0;
            parent[neighbour] = arc ^ 1;
            timestamp[neighbour] = timestamp[node];
            distance[neighbour] = distance[node] + 1;
            _activate(neighbour);
          } else if (inSinkTree[neighbour] != 0) {
            bridge = arc;
            break;
          } else if (timestamp[neighbour] <= timestamp[node] && distance[neighbour] > distance[node]) {
            parent[neighbour] = arc ^ 1;
            timestamp[neighbour] = timestamp[node];
            distance[neighbour] = distance[node] + 1;
          }
        }
      } else {
        for (int arc = head[node]; arc != -1; arc = next[arc]) {
          if (capacity[arc ^ 1] <= epsilon) {
            continue;
          }
          final int neighbour = to[arc];
          final int neighbourParent = parent[neighbour];
          if (neighbourParent == BinaryGraphCut._free) {
            inSinkTree[neighbour] = 1;
            parent[neighbour] = arc ^ 1;
            timestamp[neighbour] = timestamp[node];
            distance[neighbour] = distance[node] + 1;
            _activate(neighbour);
          } else if (inSinkTree[neighbour] == 0) {
            bridge = arc ^ 1;
            break;
          } else if (timestamp[neighbour] <= timestamp[node] && distance[neighbour] > distance[node]) {
            parent[neighbour] = arc ^ 1;
            timestamp[neighbour] = timestamp[node];
            distance[neighbour] = distance[node] + 1;
          }
        }
      }

      _time++;
      if (bridge == -1) {
        current = -1;
        continue;
      }
      // The node may still touch the other tree through further arcs, so it
      // is processed again before the next active node.
      queued[node] = 1;
      current = node;
      _augment(bridge);
      _adoptOrphans();
    }
  }

  /// Marks [node] active unless it is already queued or being processed.
  void _activate(int node) {
    if (queued[node] != 0) {
      return;
    }
    queued[node] = 1;
    _active[_activeWrite] = node;
    _activeWrite = _activeWrite + 1 == _active.length ? 0 : _activeWrite + 1;
  }

  /// Takes the next still-attached active node, or `-1` when none is left.
  int _nextActive() {
    while (_activeRead != _activeWrite) {
      final int node = _active[_activeRead];
      _activeRead = _activeRead + 1 == _active.length ? 0 : _activeRead + 1;
      queued[node] = 0;
      if (parent[node] != BinaryGraphCut._free) {
        return node;
      }
    }
    return -1;
  }

  /// Detaches [node] from its tree until adoption finds it a new parent.
  void _orphan(int node) {
    parent[node] = BinaryGraphCut._orphan;
    _orphanQueue[_orphanWrite] = node;
    _orphanWrite = _orphanWrite + 1 == _orphanQueue.length ? 0 : _orphanWrite + 1;
  }

  /// Pushes the bottleneck of the path through [bridge], from source to sink tree.
  void _augment(int bridge) {
    final Int32List to = graph._to;
    final Float32List capacity = graph._capacity;
    final Float64List residual = graph._terminalResidual;
    const double epsilon = BinaryGraphCut._residualEpsilon;

    double bottleneck = capacity[bridge];
    int node = to[bridge ^ 1];
    while (parent[node] != BinaryGraphCut._terminal) {
      final int arc = parent[node];
      bottleneck = math.min(bottleneck, capacity[arc ^ 1]);
      node = to[arc];
    }
    bottleneck = math.min(bottleneck, residual[node]);
    node = to[bridge];
    while (parent[node] != BinaryGraphCut._terminal) {
      final int arc = parent[node];
      bottleneck = math.min(bottleneck, capacity[arc]);
      node = to[arc];
    }
    bottleneck = math.min(bottleneck, -residual[node]);

    capacity[bridge] -= bottleneck;
    capacity[bridge ^ 1] += bottleneck;
    node = to[bridge ^ 1];
    while (true) {
      final int arc = parent[node];
      if (arc == BinaryGraphCut._terminal) {
        residual[node] -= bottleneck;
        if (residual[node] <= epsilon) {
          _orphan(node);
        }
        break;
      }
      capacity[arc] += bottleneck;
      capacity[arc ^ 1] -= bottleneck;
      final int parentNode = to[arc];
      if (capacity[arc ^ 1] <= epsilon) {
        _orphan(node);
      }
      node = parentNode;
    }
    node = to[bridge];
    while (true) {
      final int arc = parent[node];
      if (arc == BinaryGraphCut._terminal) {
        residual[node] += bottleneck;
        if (residual[node] >= -epsilon) {
          _orphan(node);
        }
        break;
      }
      capacity[arc ^ 1] += bottleneck;
      capacity[arc] -= bottleneck;
      final int parentNode = to[arc];
      if (capacity[arc] <= epsilon) {
        _orphan(node);
      }
      node = parentNode;
    }
    flow += bottleneck;
    augmentations++;
  }

  /// Re-attaches or frees every orphan left by the last augmentation.
  void _adoptOrphans() {
    while (_orphanRead != _orphanWrite) {
      final int node = _orphanQueue[_orphanRead];
      _orphanRead = _orphanRead + 1 == _orphanQueue.length ? 0 : _orphanRead + 1;
      orphans++;
      _adopt(node, sinkTree: inSinkTree[node] != 0);
    }
  }

  /// Finds [node] the nearest valid parent in its own tree, or releases it.
  void _adopt(int node, {required bool sinkTree}) {
    final Int32List head = graph._head;
    final Int32List to = graph._to;
    final Int32List next = graph._next;
    final Float32List capacity = graph._capacity;
    const double epsilon = BinaryGraphCut._residualEpsilon;
    final int tree = sinkTree ? 1 : 0;

    int bestArc = -1;
    int bestDistance = BinaryGraphCut._infiniteDistance;
    for (int arc = head[node]; arc != -1; arc = next[arc]) {
      // A source-tree parent must be able to send flow to the node; a
      // sink-tree parent must be able to receive it.
      if ((sinkTree ? capacity[arc] : capacity[arc ^ 1]) <= epsilon) {
        continue;
      }
      final int candidate = to[arc];
      if (inSinkTree[candidate] != tree || parent[candidate] == BinaryGraphCut._free) {
        continue;
      }
      // Walk up to a terminal, or to a node already confirmed this round.
      int walker = candidate;
      int length = 0;
      while (true) {
        if (timestamp[walker] == _time) {
          length += distance[walker];
          break;
        }
        final int walkerParent = parent[walker];
        length++;
        if (walkerParent == BinaryGraphCut._terminal) {
          timestamp[walker] = _time;
          distance[walker] = 1;
          break;
        }
        if (walkerParent == BinaryGraphCut._orphan) {
          length = BinaryGraphCut._infiniteDistance;
          break;
        }
        walker = to[walkerParent];
      }
      if (length >= BinaryGraphCut._infiniteDistance) {
        continue;
      }
      if (length < bestDistance) {
        bestArc = arc;
        bestDistance = length;
      }
      // Stamp the confirmed path so later candidates stop early.
      walker = candidate;
      while (timestamp[walker] != _time) {
        timestamp[walker] = _time;
        distance[walker] = length--;
        walker = to[parent[walker]];
      }
    }

    if (bestArc != -1) {
      parent[node] = bestArc;
      timestamp[node] = _time;
      distance[node] = bestDistance + 1;
      return;
    }
    // No valid parent: free the node, orphan its children and reactivate the
    // tree neighbours that could grow into the space it leaves.
    for (int arc = head[node]; arc != -1; arc = next[arc]) {
      final int neighbour = to[arc];
      final int neighbourParent = parent[neighbour];
      if (inSinkTree[neighbour] != tree || neighbourParent == BinaryGraphCut._free) {
        continue;
      }
      if ((sinkTree ? capacity[arc] : capacity[arc ^ 1]) > epsilon) {
        _activate(neighbour);
      }
      if (neighbourParent != BinaryGraphCut._terminal && neighbourParent != BinaryGraphCut._orphan && to[neighbourParent] == node) {
        _orphan(neighbour);
      }
    }
    parent[node] = BinaryGraphCut._free;
  }
}
