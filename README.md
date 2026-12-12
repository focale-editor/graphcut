<p align="center">
  <img src="screenshots/overview.png" alt="GraphCut package illustration" width="180">
</p>

# GraphCut

GraphCut solves binary labeling problems in Dart. Give each node a cost for each label and each edge a penalty for splitting its endpoints. The solver returns a minimum-cost foreground mask and the corresponding flow.

## Supported features

- Iterative Boykov–Kolmogorov maximum flow with source and sink search trees.
- Preallocated typed storage, implicit terminal edges and symmetric pairwise costs.
- One byte per label plus flow, timings and search statistics.
- No Flutter or native runtime dependency.

## Getting started

```sh
dart pub add graphcut
```

Run this complete example with the Dart VM.

```dart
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
```

See the [usage guide](docs/usage.md) for details and limits.

## Example

Run the [example](example/graphcut_example.dart) from a local checkout.

```sh
dart pub get
dart run example/graphcut_example.dart
```

See the [contributing guidelines](CONTRIBUTING.md) for development setup and checks.

---

Built for **[Focale](https://focale-editor.app)**, an advanced local image editor. Discover what these packages make possible in a real creative workflow.
