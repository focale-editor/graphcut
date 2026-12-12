# Using GraphCut

## Energy model

For each node pay `foregroundCost` when its result byte is 1 and `backgroundCost` when it is 0. For every edge whose endpoints have different labels, add its capacity once. A large pairwise capacity discourages cutting across the edge. For a four-neighbor image grid add only the right and lower neighbors of each pixel to avoid charging twice.

Set both costs exactly once for each zero-based node. Provide the exact number of undirected edges at construction. Parallel edges add independent penalties. Self-edges and negative or non-finite costs are invalid. After solving, construct a new graph to run another cut.

## Precision and memory

Pairwise residuals use 32-bit floats. Symmetric edges accept up to `BinaryGraphCut.maximumPairwiseCapacity` to leave space for the reverse flow. Terminal differences use 64-bit floats. Residuals near or below `BinaryGraphCut.minimumEffectiveCapacity` (0.00001) may be ignored. Scale costs to keep meaningful differences well above this threshold. On a tie a node unreachable from the source receives zero.

`approximateStorageBytes` describes the graph buffers. Solving also allocates search trees, queues and the output mask. For large graphs in UI applications, construct and solve the graph in a worker isolate where available.
