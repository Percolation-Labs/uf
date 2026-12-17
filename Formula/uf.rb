class Uf < Formula
  desc "Build typed OCaml functions into CLI, HTTP and MCP interfaces"
  homepage "https://github.com/Percolation-Labs/uf"
  url "https://github.com/Percolation-Labs/uf.git",
      revision: "0215b1391f616cd0a0feb7f849ceda7019e5714a"
  version "0.5.0"

  depends_on "opam"
  depends_on "python@3.13"

  def install
    inreplace "uf", "#!/usr/bin/env python3", "#!#{Formula["python@3.13"].opt_bin}/python3.13"
    libexec.install "uf", "runtime", "examples", "readme.md", "report.html", "design.md"
    bin.install_symlink libexec/"uf"
  end

  def caveats
    "With an active opam switch, run uf setup once. Then run uf init hello."
  end

  test do
    assert_match "uf 0.5.0", shell_output("#{bin}/uf --version")
    assert_match "uf run", shell_output("#{bin}/uf run --help")
    system bin/"uf", "init", "demo"
    system bin/"uf", "init", "--orders", "orders"
    assert_path_exists testpath/"orders/checks.json"
    assert_path_exists testpath/"demo/functions.ml"
    assert_match "let%universal", (testpath/"demo/functions.ml").read
  end
end
