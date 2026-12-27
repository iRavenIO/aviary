# crds

Copies of [`go/kinds/crd`](../../../go/kinds/crd/README.md): Helm reads only files inside a chart. A test fails when
the two differ. They are templates and not in Helm's own folder `crds`, because Helm never updates that one.

<!-- source only -->
```sh
cp go/kinds/crd/aviary.iraven.io_*.yaml chart/files/crds/
```
<!-- end source only -->
