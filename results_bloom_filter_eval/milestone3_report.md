# Milestone 3 Report

Best mixed-workload configurations across Books, Facebook, and OSMC.

## Books

### Mixed Throughput (90% Insert, 10% Lookup)
- DynamicPGM: throughput=2.619 Mops/s, index_size=1703241188 bytes, variant=(LinearSearch, 32)
- LIPP: throughput=1.737 Mops/s, index_size=12102166160 bytes, variant=(n/a, n/a)
- HybridPGMLIPP: throughput=3.637 Mops/s, index_size=12028076860 bytes, variant=(owner_buffered_lipp, BinarySearch-e256-s2147483648-f134217728-bf)

### Mixed Throughput (10% Insert, 90% Lookup)
- DynamicPGM: throughput=0.790 Mops/s, index_size=1703429848 bytes, variant=(LinearSearch, 32)
- LIPP: throughput=3.537 Mops/s, index_size=12164578672 bytes, variant=(n/a, n/a)
- HybridPGMLIPP: throughput=3.319 Mops/s, index_size=12156392616 bytes, variant=(owner_buffered_lipp, BinarySearch-e64-s2147483648-f134217728-bf)

## Facebook

### Mixed Throughput (90% Insert, 10% Lookup)
- DynamicPGM: throughput=2.735 Mops/s, index_size=1705154448 bytes, variant=(BinarySearch, 64)
- LIPP: throughput=1.534 Mops/s, index_size=12938862928 bytes, variant=(n/a, n/a)
- HybridPGMLIPP: throughput=3.394 Mops/s, index_size=12810513316 bytes, variant=(owner_buffered_lipp, BinarySearch-e256-s2147483648-f134217728-bf)

### Mixed Throughput (10% Insert, 90% Lookup)
- DynamicPGM: throughput=0.657 Mops/s, index_size=1705226028 bytes, variant=(BinarySearch, 64)
- LIPP: throughput=2.648 Mops/s, index_size=12976751472 bytes, variant=(n/a, n/a)
- HybridPGMLIPP: throughput=3.645 Mops/s, index_size=12962395560 bytes, variant=(owner_buffered_lipp, BinarySearch-e64-s2147483648-f134217728-bf)

## OSMC

### Mixed Throughput (90% Insert, 10% Lookup)
- DynamicPGM: throughput=2.636 Mops/s, index_size=1703724028 bytes, variant=(BinarySearch, 64)
- LIPP: throughput=1.419 Mops/s, index_size=20894565040 bytes, variant=(n/a, n/a)
- HybridPGMLIPP: throughput=2.972 Mops/s, index_size=20761659652 bytes, variant=(owner_buffered_lipp, BinarySearch-e256-s2147483648-f134217728-bf)

### Mixed Throughput (10% Insert, 90% Lookup)
- DynamicPGM: throughput=0.901 Mops/s, index_size=1701834168 bytes, variant=(BinarySearch, 128)
- LIPP: throughput=2.881 Mops/s, index_size=21086949520 bytes, variant=(n/a, n/a)
- HybridPGMLIPP: throughput=3.071 Mops/s, index_size=21072110792 bytes, variant=(owner_buffered_lipp, BinarySearch-e64-s2147483648-f134217728-bf)
