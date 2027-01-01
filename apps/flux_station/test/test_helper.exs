# The fake helper programs of add_on_e2e_test are shell scripts.
if match?({:win32, _}, :os.type()), do: ExUnit.configure(exclude: [:unix])

ExUnit.start()
