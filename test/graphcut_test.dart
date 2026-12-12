import 'dart:math' as math;

import 'package:graphcut/graphcut.dart';
import 'package:test/test.dart';

import 'dinic_reference.dart';

/// Verifies the compact min-cut solver independently from image segmentation.
void main() {
  /// Solves one graph after applying [build].
  BinaryGraphCutResult solve(
    int nodeCount,
    int edgeCount,
    void Function(BinaryGraphCut graph) build,
  ) {
    final BinaryGraphCut graph = BinaryGraphCut(
      nodeCount: nodeCount,
      pairwiseEdgeCount: edgeCount,
    );
    build(graph);
    return graph.solve();
  }

  test('rejects unrepresentable indices and residuals before mutating the graph', () {
    expect(() => BinaryGraphCut(nodeCount: 0x40000000, pairwiseEdgeCount: 0), throwsArgumentError);
    expect(() => BinaryGraphCut(nodeCount: 2, pairwiseEdgeCount: 0x40000001), throwsArgumentError);
    final BinaryGraphCut graph = BinaryGraphCut(nodeCount: 2, pairwiseEdgeCount: 1);
    expect(() => graph.addPairwiseEdge(0, 1, double.maxFinite), throwsArgumentError);
    // At 2^127 the saturated reverse residual would round to Float32 infinity.
    expect(() => graph.addPairwiseEdge(0, 1, 1.7014118346046923e38), throwsArgumentError);
    const double limit = BinaryGraphCut.maximumPairwiseCapacity;
    graph
      ..setTerminalWeights(0, foregroundCost: 0, backgroundCost: 2 * limit)
      ..setTerminalWeights(1, foregroundCost: 2 * limit, backgroundCost: 0)
      ..addPairwiseEdge(0, 1, limit);
    expect(graph.solve().flow, limit);
  });

  test('one node takes the lower foreground cost', () {
    final BinaryGraphCutResult result = solve(1, 0, (graph) {
      graph.setTerminalWeights(0, foregroundCost: 2, backgroundCost: 7);
    });

    expect(result.sourceSide, [1]);
    expect(result.flow, closeTo(2, 1e-4));
  });

  test('one node takes the lower background cost', () {
    final BinaryGraphCutResult result = solve(1, 0, (graph) {
      graph.setTerminalWeights(0, foregroundCost: 9, backgroundCost: 3);
    });

    expect(result.sourceSide, [0]);
    expect(result.flow, closeTo(3, 1e-4));
  });

  test('a hard foreground terminal cannot become background', () {
    final BinaryGraphCutResult result = solve(1, 0, (graph) {
      graph.setTerminalWeights(0, foregroundCost: 0, backgroundCost: 1000);
    });

    expect(result.sourceSide, [1]);
  });

  test('a hard background terminal cannot become foreground', () {
    final BinaryGraphCutResult result = solve(1, 0, (graph) {
      graph.setTerminalWeights(0, foregroundCost: 1000, backgroundCost: 0);
    });

    expect(result.sourceSide, [0]);
  });

  test('a strong pairwise edge keeps ambiguous similar nodes together', () {
    final BinaryGraphCutResult result = solve(2, 1, (graph) {
      graph
        ..setTerminalWeights(0, foregroundCost: 0, backgroundCost: 6)
        ..setTerminalWeights(1, foregroundCost: 2, backgroundCost: 0)
        ..addPairwiseEdge(0, 1, 5);
    });

    expect(result.sourceSide, [1, 1]);
    expect(result.flow, closeTo(2, 1e-4));
  });

  test('a weak edge permits different labels across strong contrast', () {
    final BinaryGraphCutResult result = solve(2, 1, (graph) {
      graph
        ..setTerminalWeights(0, foregroundCost: 0, backgroundCost: 10)
        ..setTerminalWeights(1, foregroundCost: 10, backgroundCost: 0)
        ..addPairwiseEdge(0, 1, 1);
    });

    expect(result.sourceSide, [1, 0]);
    expect(result.flow, closeTo(1, 1e-4));
  });

  test('a three-node graph returns its manually known minimum cut', () {
    final BinaryGraphCutResult result = solve(3, 2, (graph) {
      graph
        ..setTerminalWeights(0, foregroundCost: 0, backgroundCost: 8)
        ..setTerminalWeights(1, foregroundCost: 4, backgroundCost: 4)
        ..setTerminalWeights(2, foregroundCost: 8, backgroundCost: 0)
        ..addPairwiseEdge(0, 1, 3)
        ..addPairwiseEdge(1, 2, 3);
    });

    expect(result.sourceSide[0], 1);
    expect(result.sourceSide[2], 0);
    expect(result.flow, closeTo(7, 1e-4));
  });

  test('a twenty-thousand-node chain is solved without recursion', () {
    const int nodeCount = 20000;
    final BinaryGraphCutResult result = solve(nodeCount, nodeCount - 1, (graph) {
      for (int node = 0; node < nodeCount; node++) {
        graph.setTerminalWeights(
          node,
          foregroundCost: node == nodeCount - 1 ? 1000 : 0,
          backgroundCost: node == 0 ? 1000 : 0,
        );
        if (node > 0) {
          graph.addPairwiseEdge(node - 1, node, 1);
        }
      }
    });

    expect(result.sourceSide.first, 1);
    expect(result.sourceSide.last, 0);
    expect(result.flow, closeTo(1, 1e-4));
  });

  test('zero capacities and isolated nodes remain numerically stable', () {
    final BinaryGraphCutResult result = solve(3, 1, (graph) {
      graph
        ..setTerminalWeights(0, foregroundCost: 0, backgroundCost: 0)
        ..setTerminalWeights(1, foregroundCost: 0, backgroundCost: 0)
        ..setTerminalWeights(2, foregroundCost: 0, backgroundCost: 0)
        ..addPairwiseEdge(0, 1, 0);
    });

    expect(result.flow, 0);
    expect(result.sourceSide, [0, 0, 0]);
  });

  test('small deterministic graphs match a brute-force min-cut oracle', () {
    final math.Random random = math.Random(731);
    for (int graphIndex = 0; graphIndex < 40; graphIndex++) {
      final int nodeCount = 2 + random.nextInt(7);
      final List<({double foreground, double background})> terminals = [
        for (int node = 0; node < nodeCount; node++)
          (
            foreground: random.nextInt(80) / 10,
            background: random.nextInt(80) / 10,
          ),
      ];
      final List<(int first, int second, double capacity)> pairs = [];
      for (int first = 0; first < nodeCount; first++) {
        for (int second = first + 1; second < nodeCount; second++) {
          if (random.nextBool()) {
            pairs.add((first, second, random.nextInt(50) / 10));
          }
        }
      }
      final BinaryGraphCutResult result = solve(nodeCount, pairs.length, (graph) {
        for (int node = 0; node < nodeCount; node++) {
          graph.setTerminalWeights(
            node,
            foregroundCost: terminals[node].foreground,
            backgroundCost: terminals[node].background,
          );
        }
        for (final (int first, int second, double capacity) in pairs) {
          graph.addPairwiseEdge(first, second, capacity);
        }
      });

      /// Total cost of the cut described by the bits of [assignment].
      double energy(int assignment) {
        double value = 0;
        for (int node = 0; node < nodeCount; node++) {
          final bool foreground = assignment & (1 << node) != 0;
          value += foreground ? terminals[node].foreground : terminals[node].background;
        }
        for (final (int first, int second, double capacity) in pairs) {
          if ((assignment & (1 << first) != 0) != (assignment & (1 << second) != 0)) {
            value += capacity;
          }
        }
        return value;
      }

      double oracle = double.infinity;
      for (int assignment = 0; assignment < 1 << nodeCount; assignment++) {
        oracle = math.min(oracle, energy(assignment));
      }
      int solvedAssignment = 0;
      for (int node = 0; node < nodeCount; node++) {
        if (result.sourceSide[node] != 0) {
          solvedAssignment |= 1 << node;
        }
      }
      expect(energy(solvedAssignment), closeTo(oracle, 2e-4), reason: 'graph $graphIndex labels');
      expect(result.flow, closeTo(oracle, 2e-4), reason: 'graph $graphIndex flow');
    }
  });

  test('image-sized grids give the same cut as the Dinic reference solver', () {
    // Boykov–Kolmogorov replaced Dinic for speed; both must return the minimal
    // source side, so the labels are compared node for node.
    final math.Random random = math.Random(2026);
    for (final int size in [16, 48, 96]) {
      for (int trial = 0; trial < 4; trial++) {
        final int nodeCount = size * size;
        final List<(double, double)> terminals = [
          for (int node = 0; node < nodeCount; node++) (random.nextDouble() * (trial.isEven ? 10 : 1), random.nextDouble() * (trial.isEven ? 10 : 1)),
        ];
        final List<(int, int, double)> pairs = [
          for (int y = 0; y < size; y++)
            for (int x = 0; x < size; x++) ...[
              if (x + 1 < size) (y * size + x, y * size + x + 1, random.nextDouble() * 5),
              if (y + 1 < size) (y * size + x, (y + 1) * size + x, random.nextDouble() * 5),
              if (x + 1 < size && y + 1 < size) (y * size + x, (y + 1) * size + x + 1, random.nextDouble() * 3),
            ],
        ];
        final BinaryGraphCut graph = BinaryGraphCut(nodeCount: nodeCount, pairwiseEdgeCount: pairs.length);
        final DinicReference reference = DinicReference(nodeCount: nodeCount, pairwiseEdgeCount: pairs.length);
        for (int node = 0; node < nodeCount; node++) {
          graph.setTerminalWeights(node, foregroundCost: terminals[node].$1, backgroundCost: terminals[node].$2);
          reference.setTerminalWeights(node, foregroundCost: terminals[node].$1, backgroundCost: terminals[node].$2);
        }
        for (final (int first, int second, double capacity) in pairs) {
          graph.addPairwiseEdge(first, second, capacity);
          reference.addPairwiseEdge(first, second, capacity);
        }
        final BinaryGraphCutResult result = graph.solve();
        final DinicReferenceResult expected = reference.solve();
        expect(result.flow, closeTo(expected.flow, expected.flow * 1e-4 + 1e-3), reason: '$size² trial $trial flow');
        expect(result.sourceSide, expected.sourceSide, reason: '$size² trial $trial labels');
      }
    }
  });
}
