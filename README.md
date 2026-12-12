<p align="center">
  <img src="screenshots/overview.png" alt="GraphCut package illustration" width="180">
</p>

# GraphCut

GraphCut finds the cheapest way to split a graph into two labels, a technique at the heart of interactive image segmentation such as GrabCut or smart selection brushes. Give each node a cost for each label and each edge a penalty for separating its endpoints. The solver returns the labeling with the lowest total cost.

It implements the Boykov–Kolmogorov maximum flow algorithm over typed arrays allocated up front, so large image graphs stay compact. It is written in pure Dart with no Flutter or native dependency, and runs equally well in a background isolate or on the server.

## Supported features

- Boykov–Kolmogorov maximum flow with source and sink search trees reused between augmentations.
- Preallocated typed storage, implicit terminal edges and symmetric pairwise costs.
- A label mask using one byte per node, with the total flow, timings and search statistics.
- Documented precision and storage limits for 32-bit and 64-bit capacities.

## Installation

Add GraphCut to a Dart project:

```sh
dart pub add graphcut
```

For a Flutter project, use `flutter pub add graphcut` instead.

## Usage

In this complete program, two neighboring pixels prefer different labels, and the edge between them costs 2 to cut:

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

It prints `Labels [1, 0], cost 2.0`: cutting the edge is cheaper than giving either pixel the label it dislikes. For an image, create one node per pixel and connect each pixel to its right and lower neighbors.

## More documentation

- [Usage guide](docs/usage.md): the energy model, precision, memory use and solving in a worker isolate.
- [API reference](https://pub.dev/documentation/graphcut/latest/)

## Example and development

The [example](example/graphcut_example.dart) contains the program above. Run it from a local checkout:

```sh
dart pub get
dart run example/graphcut_example.dart
```

See the [contributing guidelines](CONTRIBUTING.md) for development setup and checks.

---

Built for **[Focale](https://focale-editor.app)**, an advanced local image editor. Discover what these packages make possible in a real creative workflow.
