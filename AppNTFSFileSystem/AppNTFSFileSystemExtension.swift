import ExtensionFoundation
import FSKit

@main
struct AppNTFSFileSystemExtension: UnaryFileSystemExtension {
    let fileSystem = NTFSFileSystem()
}
