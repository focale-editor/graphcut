import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Result of a binary source/sink minimum cut.
@immutable
final class DinicReferenceResult {
  /// One byte per input node: one on the source side, zero on the sink side.
  final Uint8List sourceSide;

  /// Capacity of the minimum cut, equal to the maximum flow.
  final double flow;

  /// Number of residual level graphs built by Dinic.
  final int levelGraphCount;

  /// Number of source-to-sink path augmentations performed.
  final int augmentationCount;

  /// Time spent computing blocking flows, excluding final reachability.
  final Duration maxFlowDuration;

  /// Time spent finding the source side of the final cut.
  final Duration reachabilityDuration;

  /// Creates a binary graph-cut result.
  const DinicReferenceResult({
    required this.sourceSide,
    required this.flow,
    required this.levelGraphCount,
    required this.augmentationCount,
    required this.maxFlowDuration,
    required this.reachabilityDuration,
  });
}

/// A Dinic solver, kept as an independent reference for the production solver.
///
/// Both return the minimal source side of a minimum cut, so their labels must
/// agree node for node.
///
/// Input nodes exclude the source and sink, which are managed internally. A
/// source-side node has the foreground label; a sink-side node has the
/// background label. Therefore, [setTerminalWeights] connects the source with
/// the background cost and the sink with the foreground cost: the edge cut by
/// assigning a node to one side carries the cost of that assignment.
///
/// The implementation uses Dinic's level graph and iterative blocking flows.
/// Its general worst-case complexity is `O(V²E)`; explicit typed path and
/// residual arrays handle deep image-grid paths without consuming the Dart
/// call stack.
final class DinicReference {
  /// Smallest residual capacity treated as usable.
  static const double _residualEpsilon = 1e-5;

  /// Smallest capacity that can influence the residual graph.
  static const double minimumEffectiveCapacity = _residualEpsilon;

  /// Number of input nodes represented by the cut.
  final int nodeCount;

  /// Source node in the residual graph.
  late final int _source = nodeCount;

  /// Sink node in the residual graph.
  late final int _sink = nodeCount + 1;

  /// First outgoing residual arc for each graph node.
  late final Int32List _head;

  /// Destination node for each residual arc.
  late final Int32List _to;

  /// Next residual arc in the source node's adjacency list.
  late final Int32List _next;

  /// Remaining capacity for each residual arc.
  late final Float32List _capacity;

  /// Whether each input node already owns its unique terminal pair.
  late final Uint8List _terminalSet;

  /// Number of residual arcs written into the fixed-capacity arrays.
  int _arcCount = 0;

  /// Number of nodes whose terminal weights have been supplied.
  int _terminalCount = 0;

  /// Whether [solve] has consumed the residual capacities.
  bool _solved = false;

  /// Creates a solver sized for all terminal and pairwise edges.
  ///
  /// [pairwiseEdgeCount] is the number of undirected node pairs. Sizing is
  /// exact: every node contributes two terminal edges, and every logical edge
  /// needs two residual arcs.
  DinicReference({required this.nodeCount, required int pairwiseEdgeCount}) {
    if (nodeCount <= 0) {
      throw ArgumentError.value(nodeCount, 'nodeCount', 'must be positive');
    }
    if (pairwiseEdgeCount < 0) {
      throw ArgumentError.value(pairwiseEdgeCount, 'pairwiseEdgeCount', 'cannot be negative');
    }
    final int graphNodeCount = nodeCount + 2;
    final int maximumArcCount = nodeCount * 4 + pairwiseEdgeCount * 2;
    _head = Int32List(graphNodeCount)..fillRange(0, graphNodeCount, -1);
    _to = Int32List(maximumArcCount);
    _next = Int32List(maximumArcCount);
    _capacity = Float32List(maximumArcCount);
    _terminalSet = Uint8List(nodeCount);
  }

  /// Number of residual arcs in the fully constructed graph.
  int get residualArcCount => _arcCount;

  /// Approximate bytes occupied by the graph's typed storage.
  int get approximateStorageBytes => _head.lengthInBytes + _to.lengthInBytes + _next.lengthInBytes + _capacity.lengthInBytes + _terminalSet.lengthInBytes;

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
    _addArcPair(_source, node, backgroundCost, 0);
    _addArcPair(node, _sink, foregroundCost, 0);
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
    _addArcPair(first, second, capacity, capacity);
  }

  /// Computes the maximum flow and returns the corresponding minimum cut.
  DinicReferenceResult solve() {
    _checkMutable();
    if (_terminalCount != nodeCount) {
      throw StateError('Terminal weights must be set exactly once for every node.');
    }
    if (_arcCount != _capacity.length) {
      throw StateError('The declared pairwise edge count does not match the added edges.');
    }
    _solved = true;

    final Int32List levels = Int32List(nodeCount + 2);
    final Int32List currentArc = Int32List(nodeCount + 2);
    final Int32List queue = Int32List(nodeCount + 2);
    final Int32List pathNodes = Int32List(nodeCount + 2);
    final Int32List pathEdges = Int32List(nodeCount + 2);
    final Float64List bottlenecks = Float64List(nodeCount + 2);
    final Stopwatch maxFlowStopwatch = Stopwatch()..start();
    double flow = 0;
    int levelGraphCount = 0;
    int augmentationCount = 0;
    while (_buildLevelGraph(levels, queue)) {
      levelGraphCount++;
      currentArc.setAll(0, _head);
      final ({int augmentations, double flow}) blockingFlow = _sendBlockingFlow(
        levels,
        currentArc,
        pathNodes,
        pathEdges,
        bottlenecks,
      );
      flow += blockingFlow.flow;
      augmentationCount += blockingFlow.augmentations;
    }
    maxFlowStopwatch.stop();
    final Stopwatch reachabilityStopwatch = Stopwatch()..start();
    final Uint8List sourceSide = _sourceReachability(queue);
    reachabilityStopwatch.stop();

    return DinicReferenceResult(
      sourceSide: sourceSide,
      flow: flow,
      levelGraphCount: levelGraphCount,
      augmentationCount: augmentationCount,
      maxFlowDuration: maxFlowStopwatch.elapsed,
      reachabilityDuration: reachabilityStopwatch.elapsed,
    );
  }

  /// Builds one residual level graph and reports whether the sink is reachable.
  bool _buildLevelGraph(Int32List levels, Int32List queue) {
    levels.fillRange(0, levels.length, -1);
    int readIndex = 0;
    int writeIndex = 0;
    levels[_source] = 0;
    queue[writeIndex++] = _source;
    while (readIndex < writeIndex) {
      final int node = queue[readIndex++];
      for (int edge = _head[node]; edge != -1; edge = _next[edge]) {
        final int destination = _to[edge];
        if (_capacity[edge] <= _residualEpsilon || levels[destination] != -1) {
          continue;
        }
        levels[destination] = levels[node] + 1;
        queue[writeIndex++] = destination;
      }
    }
    return levels[_sink] != -1;
  }

  /// Sends a complete blocking flow without recursive path traversal.
  ///
  /// Natural images can produce residual paths thousands of pixels long. An
  /// explicit path stack avoids overflowing Dart's call stack while preserving
  /// the same Dinic current-arc pruning as the recursive formulation.
  ({int augmentations, double flow}) _sendBlockingFlow(
    Int32List levels,
    Int32List currentArc,
    Int32List pathNodes,
    Int32List pathEdges,
    Float64List bottlenecks,
  ) {
    pathNodes[0] = _source;
    bottlenecks[0] = double.maxFinite;
    int depth = 0;
    double total = 0;
    int augmentations = 0;

    while (depth >= 0) {
      final int node = pathNodes[depth];
      if (node == _sink) {
        final double amount = bottlenecks[depth];
        total += amount;
        augmentations++;
        for (int pathIndex = 0; pathIndex < depth; pathIndex++) {
          final int edge = pathEdges[pathIndex];
          _capacity[edge] -= amount;
          _capacity[edge ^ 1] += amount;
          if (_capacity[edge] <= _residualEpsilon) {
            currentArc[pathNodes[pathIndex]] = _next[edge];
          }
        }
        depth = 0;
        bottlenecks[0] = double.maxFinite;
        continue;
      }

      int edge = currentArc[node];
      while (edge != -1 && (_capacity[edge] <= _residualEpsilon || levels[_to[edge]] != levels[node] + 1)) {
        edge = _next[edge];
        currentArc[node] = edge;
      }
      if (edge == -1) {
        levels[node] = -1;
        if (depth == 0) {
          break;
        }
        depth--;
        final int parent = pathNodes[depth];
        currentArc[parent] = _next[pathEdges[depth]];
        continue;
      }

      pathEdges[depth] = edge;
      pathNodes[depth + 1] = _to[edge];
      bottlenecks[depth + 1] = math.min(bottlenecks[depth], _capacity[edge]);
      depth++;
    }
    return (augmentations: augmentations, flow: total);
  }

  /// Returns input nodes reachable from the source in the residual graph.
  Uint8List _sourceReachability(Int32List queue) {
    final Uint8List reachable = Uint8List(nodeCount + 2);
    int readIndex = 0;
    int writeIndex = 0;
    reachable[_source] = 1;
    queue[writeIndex++] = _source;
    while (readIndex < writeIndex) {
      final int node = queue[readIndex++];
      for (int edge = _head[node]; edge != -1; edge = _next[edge]) {
        final int destination = _to[edge];
        if (_capacity[edge] <= _residualEpsilon || reachable[destination] != 0) {
          continue;
        }
        reachable[destination] = 1;
        queue[writeIndex++] = destination;
      }
    }
    return Uint8List.sublistView(reachable, 0, nodeCount);
  }

  /// Appends a forward residual arc and its reverse arc.
  void _addArcPair(int from, int to, double forwardCapacity, double reverseCapacity) {
    if (_arcCount + 2 > _capacity.length) {
      throw StateError('More graph edges were added than declared.');
    }
    _to[_arcCount] = to;
    _capacity[_arcCount] = forwardCapacity;
    _next[_arcCount] = _head[from];
    _head[from] = _arcCount++;
    _to[_arcCount] = from;
    _capacity[_arcCount] = reverseCapacity;
    _next[_arcCount] = _head[to];
    _head[to] = _arcCount++;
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
