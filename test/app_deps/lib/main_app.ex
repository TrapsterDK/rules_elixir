defmodule MainApp do
  require BuildDepApp

  def hello, do: DepApp.hello()
  def answer, do: BuildDepApp.answer()
end
