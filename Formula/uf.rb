class Uf < Formula
  desc "Build typed OCaml functions into CLI, HTTP, MCP and gRPC interfaces"
  homepage "https://github.com/Percolation-Labs/uf"
  url "https://github.com/Percolation-Labs/uf.git",
      revision: "a6261caaa49bfeb54beb968dae798de3b6b32a32"
  version "0.6.0"
  license "MIT"

  depends_on "opam"
  depends_on "ocaml" => :build
  depends_on "protobuf"
  depends_on "zlib"

  def install
    system "ocamlopt", "-I", "+unix", "-c", "cli/bootstrap.ml", "-o", "bootstrap.cmx"
    system "ocamlopt", "-I", "+unix", "unix.cmxa", "bootstrap.cmx", "-o", "uf"
    libexec.install "uf", "cli", "runtime", "examples", "readme.md", "report.html", "design.md", "docs", "license"
    bin.install_symlink libexec/"uf"
  end

  def caveats
    "With an active opam switch, run uf setup once. Then run uf init hello."
  end

  test do
    assert_match "uf 0.6.0", shell_output("#{bin}/uf --version")
    assert_match "uf doctor", shell_output("#{bin}/uf doctor --help")
    assert_match "executable:", shell_output("#{bin}/uf --build-info")
    (testpath/"existing").mkpath
    (testpath/"existing/.gitignore").write "keep-me\n"
    system bin/"uf", "init", "existing"
    assert_match "keep-me\n.uf/\n.ufs/\n.env\n", (testpath/"existing/.gitignore").read
    system bin/"uf", "init", "demo"
    system bin/"uf", "init", "--orders", "orders"
    system bin/"uf", "init", "--pipelines", "pipelines"
    system bin/"uf", "init", "--conversations", "conversations"
    system bin/"uf", "init", "--webhooks", "webhooks"
    assert_path_exists testpath/"pipelines/topics.sql"
    assert_path_exists testpath/"orders/checks.json"
    assert_path_exists testpath/"conversations/uf.json"
    assert_path_exists testpath/"conversations/functions.ml"
    assert_path_exists testpath/"webhooks/uf.json"
    assert_path_exists testpath/"webhooks/functions.ml"
    assert_path_exists testpath/"webhooks/readme.md"
    assert_path_exists testpath/"demo/functions.ml"
    assert_match "let%universal", (testpath/"demo/functions.ml").read
  end
end
