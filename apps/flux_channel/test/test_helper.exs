# The AXIP/flux_rawfd tests are Unix-only (raw sockets + AF_UNIX SCM_RIGHTS fd
# passing). Skip anything tagged :unix when running on Windows.
if match?({:win32, _}, :os.type()), do: ExUnit.configure(exclude: [:unix])

ExUnit.start()
