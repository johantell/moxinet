defmodule MoxinetTest do
  use ExUnit.Case, async: true

  doctest Moxinet

  defmodule FakeRouter do
    use Plug.Router

    get "/" do
      send_resp(conn, 200, "Hello world")
    end
  end

  describe "start/1" do
    test "starts the `SignatureStorage`" do
      {:ok, pid} =
        Moxinet.start(
          port: 0000,
          router: FakeRouter,
          name: FakeMoxinet,
          signature_storage: FakeSignatureStorage
        )

      assert true == Process.alive?(pid)
      assert true == FakeSignatureStorage |> Process.whereis() |> Process.alive?()
    end
  end

  describe "build_mock_header/1" do
    test "returns a tuple with header name and base64 encoded reference of a pid" do
      current_pid = self()
      pid_string = current_pid |> :erlang.term_to_binary() |> Base.encode64()

      assert {"x-moxinet-ref", ^pid_string} = Moxinet.build_mock_header(current_pid)
    end
  end

  describe "pid_reference/1" do
    test "turns a pid into a text reference" do
      pid = self()

      reference = Moxinet.pid_reference(pid)

      assert "" <> _ = reference
      assert 40 = String.length(reference)
    end
  end

  describe "allow/2" do
    test "allows a spawned process to access parent process mocks" do
      parent = self()

      Moxinet.FakeRouter.FakeMock.expect(:get, "/fakemock/allowed", fn _body ->
        %Moxinet.Response{status: 200, body: "allowed"}
      end)

      spawn(fn ->
        callers = Process.get(:"$callers") || [self()]

        assert :error = NimbleOwnership.fetch_owner(Moxinet.SignatureStorage, callers, :mocks)

        :ok = Moxinet.allow(parent, self())

        send(parent, NimbleOwnership.fetch_owner(Moxinet.SignatureStorage, callers, :mocks))
      end)

      assert_receive {:ok, ^parent}
    end

    test "returns error when pid_with_access has no ownership" do
      other_pid = spawn(fn -> :ok end)

      task =
        Task.async(fn ->
          Moxinet.allow(other_pid, self())
        end)

      assert {:error, _reason} = Task.await(task)
    end
  end

  describe "expect/5 verification on exit" do
    # These tests run `Moxinet.expect/5` in a stand-in "test process" registered with
    # ExUnit's on_exit handler. That lets us run its on_exit callbacks the way ExUnit does,
    # after the process has exited, and look at the result instead of failing this test.
    #
    # `ExUnit.OnExitHandler` is a private ExUnit API, so these tests may need updating
    # when Elixir changes.

    test "fails when an expectation was never used" do
      pid = run_fake_test(fn -> expect_fake_mock("/never-used") end)

      assert {:error, %Moxinet.UnusedExpectationsError{} = error, _stacktrace} =
               ExUnit.OnExitHandler.run(pid, 5_000)

      assert error.test_pid == pid
      assert [{%{path: "/never-used"}, _mocks}] = error.signatures
    end

    test "passes when every expectation was used" do
      pid =
        run_fake_test(fn ->
          expect_fake_mock("/used")
          use_fake_mock("/used")
        end)

      assert :ok = ExUnit.OnExitHandler.run(pid, 5_000)
    end

    test "only reports the expectations that were not used" do
      pid =
        run_fake_test(fn ->
          expect_fake_mock("/used")
          expect_fake_mock("/not-used")
          use_fake_mock("/used")
        end)

      assert {:error, %Moxinet.UnusedExpectationsError{} = error, _stacktrace} =
               ExUnit.OnExitHandler.run(pid, 5_000)

      assert [{%{path: "/not-used"}, _mocks}] = error.signatures
    end

    test "removes the stored expectations once verification has run" do
      pid = run_fake_test(fn -> expect_fake_mock("/cleanup") end)

      _result = ExUnit.OnExitHandler.run(pid, 5_000)

      assert nil == NimbleOwnership.get_owned(Moxinet.SignatureStorage, pid)
    end

    test "removes the stored expectations even when verification succeeds" do
      pid =
        run_fake_test(fn ->
          expect_fake_mock("/cleanup-used")
          use_fake_mock("/cleanup-used")
        end)

      assert :ok = ExUnit.OnExitHandler.run(pid, 5_000)

      assert nil == NimbleOwnership.get_owned(Moxinet.SignatureStorage, pid)
    end
  end

  # Runs `fun` in a fresh process registered with ExUnit's on_exit handler, as ExUnit does
  # for a test process, and waits for that process to exit before returning its pid.
  defp run_fake_test(fun) do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        receive do
          :run -> :ok
        end

        fun.()
        send(parent, {:fake_test_done, self()})
      end)

    :ok = ExUnit.OnExitHandler.register(pid)
    send(pid, :run)

    assert_receive {:fake_test_done, ^pid}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

    # Make sure the storage has handled the owner's :DOWN message before on_exit runs,
    # as it would have in a real test run.
    _state = :sys.get_state(Moxinet.SignatureStorage)

    pid
  end

  defp expect_fake_mock(path) do
    :ok =
      Moxinet.FakeRouter.FakeMock.expect(:get, path, fn _body ->
        %Moxinet.Response{status: 200}
      end)
  end

  defp use_fake_mock(path) do
    {:ok, _callback} =
      Moxinet.SignatureStorage.find_signature(
        Moxinet.FakeRouter.FakeMock,
        self(),
        :get,
        path
      )
  end
end
