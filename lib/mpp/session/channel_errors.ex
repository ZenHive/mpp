defmodule MPP.Session.ChannelErrors do
  @moduledoc false

  alias MPP.Errors
  alias MPP.Methods.Tempo.MachineToken
  alias MPP.Session.Channel

  @doc "The error for a channel that stopped accepting payments but is not closed yet."
  @spec closing(:channel_closing | :channel_close_requested) :: Errors.t()
  def closing(:channel_closing), do: Errors.new(:channel_closed, "channel is closing")
  def closing(:channel_close_requested), do: Errors.new(:channel_closed, "channel has a pending close request")

  @doc """
  Link an insufficient-balance error on a Tempo mainnet MACH channel to the MACH
  onramp, where the payer gets MACH to top the channel up (mppx ChannelStore.ts
  `insufficientBalance`).
  """
  @spec put_funding_link(Errors.t(), Channel.t()) :: Errors.t()
  def put_funding_link(%Errors{} = error, %Channel{chain_id: chain_id, token: token, payer: payer}) do
    if MachineToken.mach?(chain_id, token),
      do: Errors.put_funding_url(error, MachineToken.funding_url(chain_id, payer)),
      else: error
  end
end
