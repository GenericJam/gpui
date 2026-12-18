defmodule GPUI.Test.NativeError do
  @moduledoc "Raised when a deterministic native UI operation fails."

  defexception [:operation, :subject, :reason, :ui]

  @impl Exception
  def message(%__MODULE__{} = error) do
    subject = if is_nil(error.subject), do: "", else: " for #{inspect(error.subject)}"
    "GPUI native test #{error.operation} failed#{subject}: #{reason(error.reason)}"
  end

  # The session process exits with the exception a render raised (a view's own error).
  defp reason(reason) when is_binary(reason), do: reason

  defp reason({exception, stacktrace}) when is_exception(exception) and is_list(stacktrace),
    do: Exception.format(:error, exception, stacktrace)

  defp reason(reason), do: inspect(reason)
end
