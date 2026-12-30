# Weavon 0.3.3

文档互转用的内置程序（docs/converter-design.md 17），编译时放进 `SyTools.app/Contents/Helpers/weavon`。

`weavon` 由官方发布的两个版本合成（Apple 芯片 + Intel），没有改动代码，只重新做了临时签名：

| 文件（github.com/weavon/weavon/releases/tag/v0.3.3） | SHA-256 |
|---|---|
| weavon-v0.3.3-aarch64-apple-darwin.tar.gz | 6748e61fdd8c739bdfa0cffcebeb3003081f2dcfef4c57051af4bfc7c617763a |
| weavon-v0.3.3-x86_64-apple-darwin.tar.gz | 1f468f952b8dedf6982ccde639fa4be67ac0ef27315ecde6763c39b1e4ddb207 |

合成步骤：

```bash
lipo -create <arm64>/weavon <x86_64>/weavon -output Vendor/Weavon/weavon
```

```bash
codesign --force --sign - --options runtime --identifier com.syferie.SyTools.weavon Vendor/Weavon/weavon
```

`--options runtime` 不能省：打包时 Xcode 用正式证书重签会沿用这个标记，没有它公证不过。

升级时：核对校验值，同步更新 `WeavonEngine.version` 和 `SyTools/Tools/Convert/Weavon/` 里的许可证文件，跑 `WeavonTests`、`DocumentConvertTests`。
许可证：MIT / Apache-2.0。
