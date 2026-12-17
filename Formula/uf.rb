class Uf < Formula
  desc "Build typed OCaml functions into HTTP and MCP services"
  homepage "https://github.com/Percolation-Labs/uf"
  url "https://github.com/Percolation-Labs/uf.git",
      tag: "v0.2.1",
      revision: "e4b9ba8f8e929f199b8f1be3194fca9d26565efe"
  version "0.2.1"

  depends_on "opam"
  depends_on "python@3.13"

  def install
    inreplace "uf", "#!/usr/bin/env python3", "#!#{Formula["python@3.13"].opt_bin}/python3.13"
    libexec.install "uf", "runtime", "examples", "readme.md", "report.html"
    bin.install_symlink libexec/"uf"
  end

  def caveats
    "With an active opam switch, run uf setup once. Then run uf init hello."
  end

  test do
    assert_match "uf 0.2.1", shell_output("#{bin}/uf --version")
    system bin/"uf", "init", "demo"
    assert_path_exists testpath/"demo/functions.ml"
    assert_match "let%universal", (testpath/"demo/functions.ml").read
  end
end
