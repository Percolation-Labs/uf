class Uf < Formula
  desc "Build typed OCaml functions into CLI, HTTP, MCP and gRPC interfaces"
  homepage "https://github.com/Percolation-Labs/uf"
  url "https://github.com/Percolation-Labs/uf.git",
      revision: "9fe7ba79aa4683418cceeb1554c708b770951870"
  version "0.5.0"
  license "MIT"
  revision 3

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
    assert_match "uf 0.5.0", shell_output("#{bin}/uf --version")
    assert_match "uf doctor", shell_output("#{bin}/uf doctor --help")
    system bin/"uf", "init", "demo"
    system bin/"uf", "init", "--orders", "orders"
    system bin/"uf", "init", "--pipelines", "pipelines"
    assert_path_exists testpath/"pipelines/topics.sql"
    assert_path_exists testpath/"orders/checks.json"
    assert_path_exists testpath/"demo/functions.ml"
    assert_match "let%universal", (testpath/"demo/functions.ml").read
  end
end
