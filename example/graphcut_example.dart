import 'package:graphcut/graphcut.dart';

/// Separates two adjacent pixels whose preferred labels differ.
void main() {
  final BinaryGraphCut graph = BinaryGraphCut(nodeCount: 2, pairwiseEdgeCount: 1)
    ..setTerminalWeights(0, foregroundCost: 0, backgroundCost: 6)
    ..setTerminalWeights(1, foregroundCost: 5, backgroundCost: 0)
    ..addPairwiseEdge(0, 1, 2);
  final BinaryGraphCutResult cut = graph.solve();
  print('Labels ${cut.sourceSide}, cost ${cut.flow}');
}
